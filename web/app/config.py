from datetime import timedelta, timezone
from pathlib import Path
import os


# Every stored timestamp and every "today" (applied dates, the dashboard week)
# is India Standard Time, whatever the host or container clock is set to.
IST = timezone(timedelta(hours=5, minutes=30))


PROJECT_ROOT = Path(__file__).resolve().parent.parent


def load_env_file(path: str | Path | None = None) -> None:
    env_path = Path(path) if path is not None else PROJECT_ROOT / ".env"
    if not env_path.exists():
        return
    for line in env_path.read_text().splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or "=" not in stripped:
            continue
        key, value = stripped.split("=", 1)
        os.environ.setdefault(key.strip(), value.strip().strip('"').strip("'"))


def project_path(value: str | Path) -> Path:
    """A data path from the environment; relative ones are relative to web/, not the working directory."""
    path = Path(value)
    return path if path.is_absolute() else PROJECT_ROOT / path


load_env_file()
STATIC_DIR = PROJECT_ROOT / "static"
TEMPLATES_DIR = PROJECT_ROOT / "templates"
UPLOADS_DIR = project_path(os.getenv("UPLOADS_DIR") or "uploads")
BACKUPS_DIR = project_path(os.getenv("BACKUPS_DIR") or "backups")


def allowed_hosts() -> set[str]:
    """Host names the app answers to (ALLOWED_HOSTS, comma separated); others get a 400."""
    raw = os.getenv("ALLOWED_HOSTS", "localhost,127.0.0.1,[::1]")
    return {host.strip().strip("[]").lower() for host in raw.split(",") if host.strip()}


def backup_retention() -> int:
    """How many safety backups and previous-* folders to keep (default 10)."""
    try:
        return max(1, int(os.getenv("BACKUP_RETENTION", "10")))
    except ValueError:
        return 10


def weekly_target() -> int:
    try:
        return max(1, int(os.getenv("WEEKLY_TARGET", "25")))
    except ValueError:
        return 25
