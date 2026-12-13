from urllib.parse import urlsplit

from fastapi.templating import Jinja2Templates

from app.config import TEMPLATES_DIR
from app.models import display_label


def is_web_url(value: object) -> bool:
    """True for http/https links; other schemes are shown as plain text."""
    try:
        parsed = urlsplit(str(value or "").strip())
    except ValueError:
        return False
    return parsed.scheme.lower() in {"http", "https"} and bool(parsed.netloc)


templates = Jinja2Templates(directory=str(TEMPLATES_DIR))
templates.env.tests["web_url"] = is_web_url
templates.env.filters["label"] = display_label
