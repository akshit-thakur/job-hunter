"""Tests for the JSON API for scripts (/stats, POST /applications, capture)."""

from app.queries import create_application
import base64
import pytest


CAPTURE_PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a9WQAAAAASUVORK5CYII="
)


def test_capture_saves_evidence_for_manual_review(client, monkeypatch):
    import app.queries as queries
    from datetime import datetime
    from app.config import IST
    monkeypatch.setattr(queries, "ist_now", lambda: datetime(2026, 10, 28, 12, 0, tzinfo=IST))
    from app.queries import get_application, list_application_images
    response = client.post(
        "/applications/capture", data={"url": "https://example.com/job"},
        files={"image": ("posting.png", CAPTURE_PNG, "image/png")},
    )
    assert response.status_code == 201
    application_id = response.json()["id"]
    application = get_application(application_id)
    assert application["company"] == application["role_title"] == "Needs review"
    from app.queries import ist_today
    assert application["status"] == "applied"
    assert application["applied_date"] == ist_today().isoformat()
    assert application["jd_url"] == "https://example.com/job"
    images = list_application_images(application_id)
    assert len(images) == 1
    assert client.get("/uploads/" + images[0]["stored_path"]).content == CAPTURE_PNG
    assert images[0]["stored_path"] in client.get(f"/applications/{application_id}").text
    assert client.get("/stats").json()["applied"] == 1
    image_url = "/uploads/" + images[0]["stored_path"]
    edit = client.get(f"/applications/{application_id}/edit")
    assert f'src="{image_url}"' in edit.text
    invalid = client.post(f"/applications/{application_id}/edit", data={"company": ""})
    assert invalid.status_code == 400
    assert f'src="{image_url}"' in invalid.text
    view = client.get(f"/applications/{application_id}/view")
    assert view.status_code == 200
    assert f'src="{image_url}"' in view.text
    assert '<form' not in view.text
    assert f'/applications/{application_id}/edit' not in view.text
    assert f'data-view-url="/applications/{application_id}"' in client.get('/applications').text


@pytest.mark.parametrize("url,image", [
    ("javascript:alert(1)", CAPTURE_PNG),
    ("", CAPTURE_PNG),
    ("https://example.com", b"not an image"),
    ("https://example.com", CAPTURE_PNG + b"x" * (10 * 1024 * 1024)),
])
def test_capture_rejects_invalid_input_without_creating_application(client, url, image):
    response = client.post("/applications/capture", data={"url": url},
                           files={"image": ("posting.png", image, "image/png")})
    assert response.status_code in {400, 422}
    assert client.get("/stats").json()["total"] == 0


def test_capture_cleans_up_when_attachment_storage_fails(client, monkeypatch):
    from app.routes import applications
    def fail(*args, **kwargs):
        raise OSError("Disk full")
    monkeypatch.setattr(applications, "insert_application_image", fail)
    with pytest.raises(OSError, match="Disk full"):
        client.post("/applications/capture", data={"url": "https://example.com/job"},
                    files={"image": ("posting.png", CAPTURE_PNG, "image/png")})
    assert client.get("/stats").json()["total"] == 0
    assert not list(applications.UPLOADS_DIR.rglob("*.png"))


def _app_data(**overrides):
    base = {
        "company": "ApiCo",
        "role_title": "Engineer",
        "location": None,
        "work_mode": "remote",
        "source": "linkedin",
        "jd_url": None,
        "salary_min": None,
        "salary_max": None,
        "status": "applied",
        "job_description": None,
        "applied_date": "2026-08-01",
        "notes": None,
    }
    return {**base, **overrides}


def test_stats_empty(client):
    resp = client.get("/stats")
    assert resp.status_code == 200
    body = resp.json()
    assert body["applied"] == 0
    assert body["interviewing"] == 0
    assert body["active"] == 0
    assert body["total"] == 0
    assert "submitted_this_week" in body
    assert "weekly_target" in body


def test_stats_counts(client, tmp_db):
    create_application(_app_data(company="A", status="applied"))
    create_application(_app_data(company="B", status="hr_screen"))
    create_application(_app_data(company="C", status="tech_round"))
    create_application(_app_data(company="D", status="saved", applied_date=None))
    create_application(_app_data(company="E", status="rejected"))

    resp = client.get("/stats")
    assert resp.status_code == 200
    body = resp.json()
    # applied = everything except saved
    assert body["applied"] == 4
    # interviewing = hr_screen + tech_round + final_round
    assert body["interviewing"] == 2
    # active = not offer/rejected/withdrawn
    assert body["active"] == 4
    assert body["total"] == 5


def test_post_application_creates_row(client):
    resp = client.post(
        "/applications",
        json={
            "company": "MenuBar Co",
            "role": "iOS Engineer",
            "url": "https://example.com/jobs/1",
            "status": "applied",
            "notes": "From menu bar",
            "job_description": "Build iOS features.",
        },
    )
    assert resp.status_code == 201
    body = resp.json()
    assert body["id"] >= 1
    assert body["company"] == "MenuBar Co"
    assert body["role"] == "iOS Engineer"
    assert body["url"] == "https://example.com/jobs/1"
    assert body["status"] == "applied"
    assert body["notes"] == "From menu bar"
    assert body["job_description"] == "Build iOS features."
    assert body["source"] == "company_site"
    assert body["work_mode"] == "unknown"

    stats = client.get("/stats").json()
    assert stats["applied"] == 1
    assert stats["total"] == 1


def test_post_application_defaults_status(client):
    resp = client.post(
        "/applications",
        json={"company": "DefaultCo", "role": "Backend"},
    )
    assert resp.status_code == 201
    assert resp.json()["status"] == "applied"


def test_post_application_trims_compact_form_values(client):
    resp = client.post(
        "/applications",
        json={
            "company": "  Trim Co  ",
            "role": "  Engineer  ",
            "url": "  https://example.com/job  ",
            "notes": "  Follow up Friday  ",
            "job_description": "  Python and SQL  ",
        },
    )
    assert resp.status_code == 201
    assert resp.json() == {
        "id": resp.json()["id"],
        "company": "Trim Co",
        "role": "Engineer",
        "url": "https://example.com/job",
        "status": "applied",
        "notes": "Follow up Friday",
        "job_description": "Python and SQL",
        "source": "company_site",
        "work_mode": "unknown",
        "location": None,
    }


def test_post_application_accepts_structured_quick_add_fields(client):
    resp = client.post(
        "/applications",
        json={
            "company": "StructuredCo",
            "role": "Backend",
            "url": "https://jobs.lever.co/structured/1",
            "source": "linkedin",
            "work_mode": "remote",
            "location": "Remote",
            "job_description": "Backend APIs",
        },
    )
    assert resp.status_code == 201
    body = resp.json()
    assert body["source"] == "linkedin"
    assert body["work_mode"] == "remote"
    assert body["location"] == "Remote"
    assert body["job_description"] == "Backend APIs"


def test_post_application_validation_error(client):
    resp = client.post(
        "/applications",
        json={"company": "", "role": "Engineer"},
    )
    assert resp.status_code == 422


def test_post_application_invalid_status(client):
    resp = client.post(
        "/applications",
        json={"company": "X", "role": "Y", "status": "not_a_status"},
    )
    assert resp.status_code == 422


def test_get_applications_html_still_works(client):
    """POST /applications is JSON; GET /applications remains the HTML list."""
    resp = client.get("/applications")
    assert resp.status_code == 200
    assert b"Applications" in resp.content


def _capture(client, **data):
    return client.post("/applications/capture", data={"url": "https://www.linkedin.com/jobs/view/1", **data},
                       files={"image": ("posting.png", CAPTURE_PNG, "image/png")})


def test_capture_honours_source_and_work_mode(client):
    from app.queries import get_application
    response = _capture(client, source="referral", work_mode="hybrid")
    assert response.status_code == 201
    application = get_application(response.json()["id"])
    assert (application["source"], application["work_mode"]) == ("referral", "hybrid")


@pytest.mark.parametrize("source", ["", "other"])
def test_capture_infers_source_when_omitted_or_other(client, source):
    from app.queries import get_application
    response = _capture(client, source=source)
    assert response.status_code == 201
    application = get_application(response.json()["id"])
    assert (application["source"], application["work_mode"]) == ("linkedin", "unknown")


@pytest.mark.parametrize("field,value", [("source", "myspace"), ("work_mode", "moon")])
def test_capture_rejects_unknown_source_or_work_mode(client, field, value):
    response = _capture(client, **{field: value})
    assert response.status_code == 422
    assert client.get("/stats").json()["total"] == 0


def test_status_update_redirects_to_detail_without_return_to(client):
    app_id = create_application(_app_data(status="applied"))
    response = client.post(f"/applications/{app_id}/status", data={"status": "hr_screen"}, follow_redirects=False)
    assert response.status_code == 303
    assert response.headers["location"] == f"/applications/{app_id}"


def test_status_update_returns_to_detail_keeping_its_safe_return_to(client):
    app_id = create_application(_app_data(status="applied"))
    response = client.post(f"/applications/{app_id}/status",
                           data={"status": "hr_screen", "return_to": "/applications?status=applied"}, follow_redirects=False)
    assert response.headers["location"] == f"/applications/{app_id}?return_to=%2Fapplications%3Fstatus%3Dapplied"
    unsafe = client.post(f"/applications/{app_id}/status",
                         data={"status": "tech_round", "return_to": "https://evil.example"}, follow_redirects=False)
    assert unsafe.headers["location"] == f"/applications/{app_id}"


@pytest.mark.parametrize("detail_query,expected", [
    ("", "/applications/{id}"),
    ("?return_to=%2Fapplications%3Fsort%3Dcompany_asc", "/applications/{id}?return_to=%2Fapplications%3Fsort%3Dcompany_asc"),
])
def test_status_form_posted_as_the_detail_page_renders_it_returns_to_detail(client, detail_query, expected):
    import re
    app_id = create_application(_app_data(status="applied"))
    page = client.get(f"/applications/{app_id}{detail_query}").text
    form = re.search(r'<form method="post" action="(/applications/\d+/status)".*?</form>', page, re.S)
    fields = dict(re.findall(r'<input type="hidden" name="([^"]+)" value="([^"]*)"', form.group(0)))
    response = client.post(form.group(1), data={**{key: value.replace("&amp;", "&") for key, value in fields.items()}, "status": "hr_screen"})
    assert response.headers["location"] == expected.format(id=app_id)
