import csv
import re
from io import StringIO
from urllib.parse import quote

import pytest

from app.queries import (
    create_application,
    get_application,
    list_application_events,
    list_application_images,
    list_applications,
)


def _app_data(**overrides):
    base = {
        "company": "RouteCo",
        "role_title": "Tester",
        "location": None,
        "work_mode": "remote",
        "source": "linkedin",
        "jd_url": None,
        "salary_min": None,
        "salary_max": None,
        "status": "saved",
        "job_description": None,
        "applied_date": None,
        "notes": None,
    }
    return {**base, **overrides}


def test_dashboard_renders(client):
    resp = client.get("/")
    assert resp.status_code == 200
    assert b"Dashboard" in resp.content


def test_dashboard_renders_location_and_work_mode_breakdowns(client, tmp_db):
    create_application(_app_data(location="Bangalore", work_mode="remote"))
    resp = client.get("/")
    assert resp.status_code == 200
    assert b"Location Breakdown" in resp.content
    assert b"Work Mode Breakdown" in resp.content
    assert b"Closed Applications" in resp.content
    assert b"Weekly Application Target" not in resp.content
    assert b"breakdown-track" in resp.content


def test_dashboard_breakdown_bars_scale_to_total_applications(client, tmp_db):
    create_application(_app_data(status="applied", location="Bangalore", work_mode="remote"))
    create_application(_app_data(status="rejected", location="Hyderabad", work_mode="hybrid"))

    resp = client.get("/")

    assert resp.status_code == 200
    assert b"width: 50.0%" in resp.content


def test_applications_list_renders(client):
    resp = client.get("/applications")
    assert resp.status_code == 200
    assert b"Applications" in resp.content


def test_applications_list_has_location_and_sort_controls(client):
    resp = client.get("/applications?sort=company_asc")
    assert resp.status_code == 200
    assert b"Search company, role, or location" in resp.content
    assert b"Bulk edit" in resp.content
    assert b"Import" in resp.content
    assert b"Select all applications" in resp.content
    assert b"data-bulk-select hidden" in resp.content
    # The same six sort labels as the macOS app.
    sort_select = resp.text.split('id="application-sort"', 1)[1].split("</select>", 1)[0]
    labels = re.findall(r'<option value="(\w+)"[^>]*>([^<]+)</option>', sort_select)
    assert labels == [
        ("applied_status_updated", "Applied date, then status"),
        ("updated_desc", "Recently updated"),
        ("applied_desc", "Applied date"),
        ("company_asc", "Company"),
        ("location_asc", "Location"),
        ("status_asc", "Status"),
    ]
    assert 'value="company_asc" selected' in sort_select


def test_display_labels_match_the_macos_app(client, tmp_db):
    app_id = create_application(_app_data(company="LabelCo", status="hr_screen", source="linkedin", work_mode="onsite"))
    detail = client.get(f"/applications/{app_id}").text
    assert '<span class="status-pill status-hr_screen">HR Screen</span>' in detail
    assert '<span class="source-pill source-linkedin">LinkedIn</span>' in detail
    assert '<span class="mode-pill mode-onsite">Onsite</span>' in detail
    form = client.get("/applications/new").text
    assert 'value="company_site" >Company Site</option>' in form
    assert 'value="tech_round" >Tech Round</option>' in form
    assert "text-transform: capitalize" not in client.get("/static/app.css").text


def test_activity_dropdown_offers_only_manual_types(client, tmp_db):
    app_id = create_application(_app_data(company="ActivityTypesCo"))
    page = client.get(f"/applications/{app_id}").text
    dropdown = page.split('id="event_type"', 1)[1].split("</select>", 1)[0]
    assert 'value="created"' not in dropdown
    assert 'value="status_changed"' not in dropdown
    assert '<option value="follow_up_sent">Follow Up Sent</option>' in dropdown
    for event_type in ("created", "status_changed"):
        assert client.post(f"/applications/{app_id}/events", data={"event_type": event_type}).status_code == 400


def test_static_assets_are_cache_busted(client):
    resp = client.get("/")
    assert resp.status_code == 200
    assert b"app.css?v=20261027-2" in resp.content
    assert b"app.js?v=20261027-2" in resp.content


def test_application_dropdowns_render_color_codes(client):
    resp = client.get("/applications/new")
    assert resp.status_code == 200
    assert b'data-color-kind="status"' in resp.content
    assert b'class="status-option status-closed"' in resp.content
    assert b'class="source-option source-upwork"' in resp.content
    assert b'class="mode-option mode-freelance"' in resp.content


def test_bulk_update_route_updates_selected_fields(client, tmp_db):
    first = create_application(_app_data(company="BulkOne"))
    second = create_application(_app_data(company="BulkTwo"))
    response = client.post(
        "/applications/bulk-update",
        data={
            "application_ids": [str(first), str(second)],
            "status": "closed",
            "source": "upwork",
            "work_mode": "freelance",
        },
    )
    assert response.status_code == 303
    assert response.headers["location"] == "/applications"


def test_import_applications_route_creates_rows(client):
    csv_content = (
        "company,role_title,status,jd_url,source,work_mode\n"
        "ImportRouteCo,Engineer,applied,https://www.indeed.com/viewjob?jk=1,other,remote\n"
    )
    response = client.post(
        "/applications/import",
        files={"file": ("applications.csv", csv_content, "text/csv")},
    )
    assert response.status_code == 200
    token = re.search(r'name="token" value="([a-f0-9]+)"', response.text).group(1)
    response = client.post("/applications/import/commit", data={"token": token})
    assert response.status_code == 303

    page = client.get(response.headers["location"])
    assert page.status_code == 200
    assert b"Import complete" in page.content
    assert b"ImportRouteCo" in page.content


def test_import_completion_preserves_filtered_list_context(client):
    csv_content = "company,role_title,status\nContextCo,Engineer,applied\n"
    return_to = "/applications?status=applied&visibility=active"
    preview = client.post(
        "/applications/import?return_to=" + quote(return_to, safe=""),
        files={"file": ("applications.csv", csv_content, "text/csv")},
    )
    token = re.search(r'name="token" value="([a-f0-9]+)"', preview.text).group(1)
    commit = client.post("/applications/import/commit", data={"token": token})
    assert commit.status_code == 303
    assert "status=applied" in commit.headers["location"]
    assert "imported_created=1" in commit.headers["location"]


def test_import_commit_can_skip_a_valid_row(client):
    csv_content = "company,role_title,status\nSkipCo,Engineer,applied\nKeepCo,Engineer,applied\n"
    preview = client.post("/applications/import", files={"file": ("applications.csv", csv_content, "text/csv")})
    token = re.search(r'name="token" value="([a-f0-9]+)"', preview.text).group(1)
    commit = client.post("/applications/import/commit", data={"token": token, "skip_row_2": "on"})
    assert commit.status_code == 303
    assert list_applications(search="SkipCo") == []
    assert len(list_applications(search="KeepCo")) == 1


def test_import_commit_repeat_is_idempotent(client):
    preview = client.post(
        "/applications/import",
        files={"file": ("applications.csv", "company,role_title,status\nOnceCo,Engineer,applied\n", "text/csv")},
    )
    token = re.search(r'name="token" value="([a-f0-9]+)"', preview.text).group(1)
    first = client.post("/applications/import/commit", data={"token": token})
    second = client.post("/applications/import/commit", data={"token": token})
    assert first.status_code == 303
    assert second.status_code == 303
    assert second.headers["location"] == first.headers["location"]
    assert len(list_applications(search="OnceCo")) == 1


def test_import_applications_route_rejects_non_csv(client):
    response = client.post(
        "/applications/import",
        files={"file": ("applications.txt", "company\nX\n", "text/plain")},
    )
    assert response.status_code == 400


def test_import_applications_route_accepts_json(client):
    json_content = """
    {
        "job_id": "4409004132",
        "title": "AI Data EngineerMultiBank Group",
        "company": null,
        "location": "Bengaluru",
        "status": "No longer accepting applications",
        "timestamp": "Applied 3mo ago",
        "job_url": "https://www.linkedin.com/jobs/view/4409004132/",
        "scraped_at": "2026-08-15T22:46:35.675Z"
    }
    """
    response = client.post(
        "/applications/import",
        files={"file": ("applications.json", json_content, "application/json")},
    )
    assert response.status_code == 200
    token = re.search(r'name="token" value="([a-f0-9]+)"', response.text).group(1)
    response = client.post("/applications/import/commit", data={"token": token})
    assert response.status_code == 303


def test_import_commit_rejects_record_changed_after_preview(client):
    app_id = create_application(_app_data(company="StaleCo", notes="newer note"))
    csv_content = f"id,company,role_title,notes\n{app_id},StaleCo,Tester,imported note\n"
    preview = client.post("/applications/import", files={"file": ("applications.csv", csv_content, "text/csv")})
    assert preview.status_code == 200
    token = re.search(r'name="token" value="([a-f0-9]+)"', preview.text).group(1)
    from app.queries import update_application
    update_application(app_id, {"notes": "edited after preview"})
    commit = client.post("/applications/import/commit", data={"token": token})
    assert commit.status_code == 409
    assert get_application(app_id)["notes"] == "edited after preview"


def test_import_commit_rejects_competing_create_after_preview(client):
    csv_content = "company,role_title,status\nRaceCo,Engineer,applied\n"
    preview = client.post("/applications/import", files={"file": ("applications.csv", csv_content, "text/csv")})
    assert preview.status_code == 200
    token = re.search(r'name="token" value="([a-f0-9]+)"', preview.text).group(1)
    create_application(_app_data(company="RaceCo", role_title="Engineer"))
    commit = client.post("/applications/import/commit", data={"token": token})
    assert commit.status_code == 409
    assert len(list_applications(search="RaceCo")) == 1


def test_application_list_view_opens_detail_and_posting_has_its_own_label(client, tmp_db):
    with_url = create_application(_app_data(company="WithUrl", jd_url="https://example.com/job"))
    without_url = create_application(_app_data(company="WithoutUrl", jd_url="ftp://example.com/job"))
    resp = client.get("/applications")
    assert resp.status_code == 200
    assert f'data-view-url="/applications/{with_url}"' in resp.text
    assert f'data-view-url="/applications/{without_url}"' in resp.text
    assert f'href="/applications/{with_url}">View</a>' in resp.text
    assert f'href="/applications/{without_url}">View</a>' in resp.text
    assert 'href="https://example.com/job" target="_blank" rel="noopener" aria-label="Open job posting">Posting</a>' in resp.text
    assert resp.text.count(">Posting</a>") == 1


def test_application_list_normalizes_invalid_filter_values(client):
    response = client.get("/applications?status=bogus&source=bogus&work_mode=bogus&sort=bogus&visibility=bogus")
    assert response.status_code == 200
    assert 'value="applied_status_updated" selected' in response.text
    assert 'value="active" selected' in response.text


def test_filter_chip_links_preserve_other_filters_without_javascript(client):
    response = client.get("/applications?status=applied&source=linkedin&sort=updated_desc")
    assert response.status_code == 200
    assert 'href="/applications?source=linkedin&amp;sort=updated_desc"' in response.text
    assert 'href="/applications?status=applied&amp;sort=updated_desc"' in response.text


def test_application_form_renders(client):
    resp = client.get("/applications/new")
    assert resp.status_code == 200
    assert b"Add Application" in resp.content
    assert b'name="job_description"' in resp.content
    assert b'name="images"' in resp.content
    assert b'enctype="multipart/form-data"' in resp.content


def test_application_create_accepts_image_upload(client):
    response = client.post(
        "/applications/new",
        data={
            "company": "ImageCo",
            "role_title": "Screenshot Engineer",
            "status": "applied",
            "source": "naukri",
            "work_mode": "unknown",
        },
        files={"images": ("posting.png", b"\x89PNG\r\n\x1a\n", "image/png")},
    )
    assert response.status_code == 303
    app_id = int(response.headers["location"].rsplit("/", 1)[-1])

    images = list_application_images(app_id)
    assert len(images) == 1
    assert images[0]["original_filename"] == "posting.png"
    assert images[0]["content_type"] == "image/png"

    detail = client.get(response.headers["location"])
    assert detail.status_code == 200
    assert b"posting.png" in detail.content
    assert b"/uploads/application_images/" in detail.content


def test_application_create_rejects_invalid_image_without_creating_row(client):
    response = client.post(
        "/applications/new",
        data={
            "company": "BadImageCo",
            "role_title": "Screenshot Engineer",
            "status": "applied",
            "source": "naukri",
            "work_mode": "unknown",
        },
        files={"images": ("posting.jpg", b"not an image", "image/jpeg")},
    )
    assert response.status_code == 400
    assert b"Upload valid PNG, JPG, GIF, or WebP images." in response.content
    assert list_applications(search="BadImageCo") == []


def test_image_mark_inactive_hides_it_and_keeps_the_file(client, tmp_path):
    app_id = create_application(_app_data(company="DeleteImageCo"))
    upload = client.post(
        f"/applications/{app_id}/images",
        files={"images": ("posting.jpg", b"\xff\xd8\xff\xe0", "image/jpeg")},
    )
    assert upload.status_code == 303
    image = list_application_images(app_id)[0]
    image_id = image["id"]
    stored_file = tmp_path / "uploads" / image["stored_path"]
    assert stored_file.exists()

    response = client.post(f"/applications/{app_id}/images/{image_id}/delete")
    assert response.status_code == 303
    assert response.headers["location"] == f"/applications/{app_id}"
    assert list_application_images(app_id) == []
    assert stored_file.exists()
    events = list_application_events(app_id)
    assert events[0]["event_type"] == "image_deactivated"
    assert events[0]["note"] == "posting.jpg"
    assert events[0]["metadata_json"] == f'{{"image_id":{image_id}}}'


def test_failed_multi_image_upload_cleans_only_this_attempt(client, tmp_db, monkeypatch, tmp_path):
    from app.routes import applications as application_routes
    from app.routes.applications import PreparedImage
    app_id = create_application(_app_data(company="MultiImageFailureCo"))
    prepared = [
        PreparedImage("one.png", b"one", "image/png", ".png"),
        PreparedImage("two.png", b"two", "image/png", ".png"),
    ]
    real_insert = application_routes.insert_application_image
    calls = {"count": 0}
    def fail_second(*args, **kwargs):
        calls["count"] += 1
        if calls["count"] == 2:
            raise RuntimeError("injected image row failure")
        return real_insert(*args, **kwargs)
    monkeypatch.setattr(application_routes, "insert_application_image", fail_second)
    with pytest.raises(RuntimeError, match="injected image row failure"):
        application_routes.add_application_images(app_id, prepared)
    assert list_application_images(app_id, include_inactive=True) == []
    assert [event["event_type"] for event in list_application_events(app_id)] == ["created"]
    assert not list((tmp_path / "uploads" / "application_images").rglob("*.png"))


def test_application_delete_preserves_image_directory_and_visibility(client, tmp_path):
    app_id = create_application(_app_data(company="DeleteAppImageCo"))
    upload = client.post(
        f"/applications/{app_id}/images",
        files={"images": ("posting.png", b"\x89PNG\r\n\x1a\n", "image/png")},
    )
    assert upload.status_code == 303
    image_dir = tmp_path / "uploads" / "application_images" / str(app_id)
    assert image_dir.exists()

    response = client.post(f"/applications/{app_id}/delete")
    assert response.status_code == 303
    assert len(list_application_images(app_id)) == 1
    assert image_dir.exists()


def test_application_detail_renders_without_editing(client, tmp_db):
    app_id = create_application(
        _app_data(
            company="DetailCo",
            role_title="Platform Engineer",
            jd_url="https://example.com/jobs/detail",
        )
    )
    resp = client.get(f"/applications/{app_id}")
    assert resp.status_code == 200
    assert b"DetailCo" in resp.content
    assert b"Platform Engineer" in resp.content
    assert b"Duplicate as new" in resp.content
    assert b"Activity" in resp.content
    assert b"Followed up" in resp.content
    assert b"Created" in resp.content
    assert b">Open job posting<" not in resp.content
    assert b'aria-label="Open job posting"' in resp.content


def test_application_event_route_adds_activity(client, tmp_db):
    app_id = create_application(_app_data(company="ActivityCo"))
    resp = client.post(
        f"/applications/{app_id}/events",
        data={"event_type": "follow_up_sent", "note": "Sent follow-up"},
    )
    assert resp.status_code == 303
    assert resp.headers["location"] == f"/applications/{app_id}"

    events = list_application_events(app_id)
    assert events[0]["event_type"] == "follow_up_sent"
    assert events[0]["note"] == "Sent follow-up"


def test_application_event_route_can_update_status(client, tmp_db):
    app_id = create_application(_app_data(company="RejectCo", status="applied"))
    resp = client.post(
        f"/applications/{app_id}/events",
        data={"event_type": "rejected"},
    )
    assert resp.status_code == 303
    assert get_application(app_id)["status"] == "rejected"
    assert list_application_events(app_id)[0]["event_type"] == "rejected"


def test_application_list_uses_row_view_trigger(client, tmp_db):
    app_id = create_application(_app_data(company="RowCo", role_title="Row Engineer"))
    resp = client.get("/applications")
    assert resp.status_code == 200
    assert f'data-view-url="/applications/{app_id}"' in resp.text
    assert f'href="/applications/{app_id}"><' not in resp.text
    assert f'action="/applications/{app_id}/delete"' in resp.text


def test_application_delete_route_marks_row_inactive(client, tmp_db):
    app_id = create_application(_app_data(company="DeleteCo", role_title="Delete Engineer"))
    resp = client.post(f"/applications/{app_id}/delete")
    assert resp.status_code == 303
    assert resp.headers["location"] == "/applications"

    detail = client.get(f"/applications/{app_id}")
    assert detail.status_code == 200
    assert "This application is inactive" in detail.text


def test_application_detail_missing_returns_404(client):
    resp = client.get("/applications/99999")
    assert resp.status_code == 404


def test_read_only_detail_exposes_no_mutation_forms(client, tmp_db):
    app_id = create_application(_app_data(company="ReadOnlyInactiveCo"))
    client.post(f"/applications/{app_id}/delete")
    resp = client.get(f"/applications/{app_id}/view")
    assert resp.status_code == 200
    assert f'action="/applications/{app_id}/reactivate"' not in resp.text
    assert f'action="/applications/{app_id}/events"' not in resp.text
    assert f'/applications/{app_id}/edit' not in resp.text


def test_edit_page_links_keep_return_to(client, tmp_db):
    app_id = create_application(_app_data(company="ReturnCo"))
    page = client.get(f"/applications/{app_id}/edit?return_to=%2Fapplications%3Fstatus%3Dapplied").text
    assert f'href="/applications/{app_id}/view?return_to=/applications%3Fstatus%3Dapplied"' in page
    assert f'href="/applications/{app_id}?return_to=/applications%3Fstatus%3Dapplied"' in page
    plain = client.get(f"/applications/{app_id}/edit").text
    assert f'href="/applications/{app_id}/view"' in plain


def test_csv_export_headers(client):
    resp = client.get("/export.csv")
    assert resp.status_code == 200
    assert resp.headers["content-type"].startswith("text/csv")
    reader = csv.DictReader(StringIO(resp.text))
    assert set(reader.fieldnames) >= {"id", "company", "role_title", "status"}


def test_csv_export_seeded_row(client, tmp_db):
    create_application(_app_data(company="ExportCo", role_title="Lead"))
    resp = client.get("/export.csv")
    assert resp.status_code == 200
    reader = csv.DictReader(StringIO(resp.text))
    rows = list(reader)
    assert any(r["company"] == "ExportCo" and r["role_title"] == "Lead" for r in rows)


def test_csv_export_escapes_formula_prefixes(client, tmp_db):
    create_application(_app_data(company="=cmd|'/c calc'!A0", role_title="Dev"))
    resp = client.get("/export.csv")
    reader = csv.DictReader(StringIO(resp.text))
    rows = list(reader)
    assert any(r["company"] == "\t=cmd|'/c calc'!A0" for r in rows)


def _post_form(**overrides):
    base = {
        "company": "PostCo",
        "role_title": "Engineer",
        "location": "",
        "work_mode": "remote",
        "source": "linkedin",
        "jd_url": "",
        "salary_min": "",
        "salary_max": "",
        "status": "saved",
        "job_description": "",
        "applied_date": "",
        "notes": "",
    }
    return {**base, **overrides}


def test_create_application_redirects_to_edit(client):
    resp = client.post(
        "/applications/new",
        data=_post_form(job_description="Build Flask and FastAPI tools."),
    )
    assert resp.status_code == 303
    assert resp.headers["location"].startswith("/applications/")
    assert not resp.headers["location"].endswith("/edit")
    app_id = int(resp.headers["location"].rsplit("/", 1)[-1])
    application = get_application(app_id)
    assert application["job_description"] == "Build Flask and FastAPI tools."


def test_create_application_validation_error(client):
    resp = client.post("/applications/new", data=_post_form(company=""))
    assert resp.status_code == 400
    assert b"Company is required." in resp.content


def test_create_application_invalid_date(client):
    resp = client.post("/applications/new", data=_post_form(applied_date="not-a-date"))
    assert resp.status_code == 400
    assert b"Applied date must be YYYY-MM-DD." in resp.content


def test_create_application_salary_min_exceeds_max(client):
    resp = client.post(
        "/applications/new", data=_post_form(salary_min="200000", salary_max="100000")
    )
    assert resp.status_code == 400
    assert b"Minimum salary must not exceed maximum salary." in resp.content


def test_create_application_duplicate_warns_then_confirms(client):
    resp1 = client.post("/applications/new", data=_post_form())
    assert resp1.status_code == 303

    resp2 = client.post("/applications/new", data=_post_form())
    assert resp2.status_code == 200
    assert b"possible duplicate" in resp2.content

    resp3 = client.post(
        "/applications/new", data=_post_form(duplicate_confirmed="1")
    )
    assert resp3.status_code == 303


def test_edit_application_updates_and_redirects(client):
    app_id = create_application(
        {
            "company": "EditCo",
            "role_title": "Dev",
            "location": None,
            "work_mode": "remote",
            "source": "linkedin",
            "jd_url": None,
            "salary_min": None,
            "salary_max": None,
            "status": "saved",
            "job_description": None,
            "applied_date": None,
            "notes": None,
        }
    )
    resp = client.post(
        f"/applications/{app_id}/edit",
        data=_post_form(company="EditCo", status="applied"),
    )
    assert resp.status_code == 303
    assert resp.headers["location"] == f"/applications/{app_id}"

    edit_resp = client.get(f"/applications/{app_id}/edit")
    assert b"applied" in edit_resp.content


def test_edit_application_rejects_invalid_image_without_updating(client):
    app_id = create_application(_app_data(company="StableCo", status="saved"))

    resp = client.post(
        f"/applications/{app_id}/edit",
        data=_post_form(company="ChangedCo", status="applied"),
        files={"images": ("posting.png", b"not an image", "image/png")},
    )

    assert resp.status_code == 400
    application = get_application(app_id)
    assert application["company"] == "StableCo"
    assert application["status"] == "saved"
    assert list_application_images(app_id) == []


def test_edit_application_validation_error(client):
    app_id = create_application(
        {
            "company": "EditCo2",
            "role_title": "Dev",
            "location": None,
            "work_mode": "remote",
            "source": "linkedin",
            "jd_url": None,
            "salary_min": None,
            "salary_max": None,
            "status": "saved",
            "job_description": None,
            "applied_date": None,
            "notes": None,
        }
    )
    resp = client.post(
        f"/applications/{app_id}/edit", data=_post_form(company="")
    )
    assert resp.status_code == 400
    assert b"Company is required." in resp.content


def test_edit_missing_application_returns_404(client):
    resp = client.get("/applications/99999/edit")
    assert resp.status_code == 404

    resp2 = client.post("/applications/99999/edit", data=_post_form())
    assert resp2.status_code == 404


def test_dashboard_shows_applied_interviewing_and_weekly_progress(client, tmp_db, monkeypatch):
    import app.queries as queries
    from datetime import datetime
    from app.config import IST
    monkeypatch.setattr(queries, "ist_now", lambda: datetime(2026, 10, 28, 12, 0, tzinfo=IST))
    from app.queries import ist_today
    today = ist_today().isoformat()
    create_application(_app_data(company="SavedOnly", status="saved"))
    create_application(_app_data(company="AppliedNow", status="applied", applied_date=today))
    create_application(_app_data(company="Screening", status="hr_screen"))
    create_application(_app_data(company="Finals", status="final_round"))
    create_application(_app_data(company="FreelanceGig", status="tech_round", work_mode="freelance"))
    hidden = create_application(_app_data(company="InactiveInterview", status="tech_round"))
    from app.queries import dashboard_metrics, delete_application
    delete_application(hidden)
    metrics = dashboard_metrics()
    assert metrics["applied_applications"] == 3
    assert metrics["interviewing_applications"] == 2
    assert metrics["weekly_progress_percent"] == 4
    client.post("/settings", data={"weekly_target": "4"})
    resp = client.get("/")
    assert ">Applied<" in resp.text
    assert ">Interviewing<" in resp.text
    assert "1 of 4 applications this week" in resp.text
    assert 'style="width: 25%"' in resp.text


def test_dashboard_recent_rows_link_to_detail_and_back(client, tmp_db):
    app_id = create_application(_app_data(company="RecentRowCo", status="applied"))
    resp = client.get("/")
    assert f'href="/applications/{app_id}?return_to=%2F"' in resp.text
    assert "dashboard-card-link" not in resp.text
    detail = client.get(f"/applications/{app_id}?return_to=%2F")
    assert detail.status_code == 200
    assert 'href="/">Back to List</a>' in detail.text
