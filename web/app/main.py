import os
import sqlite3
from contextlib import asynccontextmanager

from urllib.parse import urlsplit

from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse, PlainTextResponse
from fastapi.staticfiles import StaticFiles

from app.config import STATIC_DIR, UPLOADS_DIR, allowed_hosts
from app.db import get_connection, init_db
from app.routes import api, applications, dashboard, export, settings


@asynccontextmanager
async def lifespan(app: FastAPI):
    init_db()
    yield


def create_app() -> FastAPI:
    app = FastAPI(title="Job Tracker", lifespan=lifespan)
    hosts = allowed_hosts()

    @app.middleware("http")
    async def local_requests_only(request: Request, call_next):
        # A Host check stops DNS rebinding (a page on evil.example resolving to
        # 127.0.0.1 and reading /export.csv). Browsers send Sec-Fetch-Site, so
        # a POST from another site (or another localhost port) is refused;
        # curl and scripts send none and are allowed.
        try:
            host = urlsplit("//" + request.headers.get("host", "")).hostname or ""
        except ValueError:
            host = ""
        if host not in hosts:
            return PlainTextResponse("Invalid host header", status_code=400)
        fetch_site = request.headers.get("sec-fetch-site")
        if request.method not in ("GET", "HEAD", "OPTIONS") and fetch_site not in (None, "same-origin", "none"):
            return PlainTextResponse("Cross-site request refused", status_code=403)
        # A browser without Sec-Fetch-Site still sends Origin on a POST; one
        # naming another host or port is another site.
        origin = request.headers.get("origin")
        if request.method not in ("GET", "HEAD", "OPTIONS") and fetch_site is None and origin is not None:
            try:
                origin_netloc = urlsplit(origin).netloc.lower()
            except ValueError:
                origin_netloc = ""
            if origin_netloc != request.headers.get("host", "").lower():
                return PlainTextResponse("Cross-site request refused", status_code=403)
        response = await call_next(request)
        if request.url.path.startswith("/uploads/"):
            # Screenshots are served with the type of their extension; never
            # let a browser sniff one into HTML.
            response.headers["X-Content-Type-Options"] = "nosniff"
        return response

    app.mount("/static", StaticFiles(directory=str(STATIC_DIR)), name="static")
    UPLOADS_DIR.mkdir(parents=True, exist_ok=True)
    app.mount("/uploads", StaticFiles(directory=str(UPLOADS_DIR)), name="uploads")
    # JSON API (GET /stats, POST /applications) before HTML routers so the
    # POST /applications handler is registered alongside GET /applications.
    app.include_router(api.router)
    app.include_router(dashboard.router)
    app.include_router(applications.router)
    app.include_router(export.router)
    app.include_router(settings.router)

    @app.get("/health")
    async def health():
        try:
            conn = get_connection()
            try:
                conn.execute("SELECT 1")
            finally:
                conn.close()
        except sqlite3.Error as exc:
            return JSONResponse(
                {"status": "error", "database": str(exc)}, status_code=503
            )
        return JSONResponse({"status": "ok", "database": "ok"})

    return app


app = create_app()


if __name__ == "__main__":
    import uvicorn

    # Reads HOST and PORT from the environment or .env (start.sh reads only the shell).
    uvicorn.run("app.main:app", host=os.getenv("HOST", "127.0.0.1"), port=int(os.getenv("PORT", "9000")))
