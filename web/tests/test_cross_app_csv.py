"""The Mac app's own CSV export must import here with no row refused.

tests/fixtures/mac-export.csv was written by the Mac app's exporter over a temporary store with every
status, source and work mode, an inactive row, a salary, a note with a line break and formula-like
cells, then had its id column removed as the README says. Regenerate it if the columns ever change.
"""

import re
from pathlib import Path

from app.models import SOURCES, STATUSES, WORK_MODES
from app.queries import list_applications, preview_applications_csv

FIXTURE = Path(__file__).parent / "fixtures" / "mac-export.csv"


def test_the_mac_apps_export_previews_with_no_row_refused(tmp_db):
    preview = preview_applications_csv(FIXTURE.read_text(encoding="utf-8"))
    assert preview["errors"] == []
    assert preview["error_rows"] == 0
    assert len(preview["rows"]) == 11


def test_the_mac_apps_export_imports_every_row(client):
    response = client.post("/applications/import", files={"file": ("mac.csv", FIXTURE.read_bytes(), "text/csv")})
    assert response.status_code == 200, response.text
    token = re.search(r'name="token" value="([a-f0-9]+)"', response.text).group(1)
    assert client.post("/applications/import/commit", data={"token": token}).status_code in (200, 303)

    rows = list_applications(visibility="all")
    assert len(rows) == 11
    assert {row["status"] for row in rows} == set(STATUSES)
    # The website reads a source of "other" as unset and infers one from the job URL (the review shows
    # it as inferred); the Mac keeps "other". Listed in the README's differences.
    assert {row["source"] for row in rows} == set(SOURCES) - {"other"}
    assert next(row for row in rows if row["company"] == "Mac Co 10")["source"] == "company_site"
    assert {row["work_mode"] for row in rows} == set(WORK_MODES)
    assert [row["company"] for row in rows if row["inactive_at"]] == ["Mac Co 2"]
    first = next(row for row in rows if row["company"] == "Mac Co 0")
    assert first["salary_min"] == 1200000
    assert first["notes"] == "first line\nsecond line"
    assert first["job_description"] == "=SUM(A1:A2)"
    assert next(row for row in rows if row["company"] == "Mac Co 1")["role_title"] == '=HYPERLINK("x")'
