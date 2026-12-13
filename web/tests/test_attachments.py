from contextlib import closing

import pytest

from app.db import get_connection
from app.queries import create_application, get_application, list_application_events, list_application_images

PNG = b"\x89PNG\r\n\x1a\n"


def _form(**overrides):
    base = {
        "company": "AttachCo", "role_title": "Engineer", "location": "", "work_mode": "remote",
        "source": "linkedin", "jd_url": "", "salary_min": "", "salary_max": "", "status": "applied",
        "job_description": "", "applied_date": "2026-08-01", "notes": "",
    }
    return {**base, **overrides}


def _two_images():
    return [("images", ("one.png", PNG + b"1", "image/png")), ("images", ("two.png", PNG + b"2", "image/png"))]


def _fail_on_second_image(monkeypatch):
    from app.routes import applications as routes
    real_insert = routes.insert_application_image
    calls = {"count": 0}

    def insert(*args, **kwargs):
        calls["count"] += 1
        if calls["count"] == 2:
            raise RuntimeError("injected failure on the second image")
        return real_insert(*args, **kwargs)

    monkeypatch.setattr(routes, "insert_application_image", insert)


def _counts():
    with closing(get_connection()) as conn:
        return tuple(conn.execute(f"select count(*) from {table}").fetchone()[0] for table in ("applications", "application_events", "application_images"))


def _files(tmp_path):
    return sorted(path for path in (tmp_path / "uploads").rglob("*") if path.is_file())


def test_create_with_images_writes_row_images_and_events_together(client, tmp_path):
    response = client.post("/applications/new", data=_form(), files=_two_images())
    assert response.status_code == 303
    app_id = int(response.headers["location"].rsplit("/", 1)[-1])
    assert sorted(image["original_filename"] for image in list_application_images(app_id)) == ["one.png", "two.png"]
    assert sorted(event["event_type"] for event in list_application_events(app_id)) == ["applied", "image_added", "image_added"]
    images = {image["original_filename"]: image["id"] for image in list_application_images(app_id)}
    image_events = [event for event in list_application_events(app_id) if event["event_type"] == "image_added"]
    assert sorted((event["note"], event["metadata_json"]) for event in image_events) == [
        ("one.png", f'{{"image_id":{images["one.png"]}}}'),
        ("two.png", f'{{"image_id":{images["two.png"]}}}'),
    ]
    assert len(_files(tmp_path)) == 2


def test_create_failure_on_second_image_leaves_no_row_event_or_file(client, monkeypatch, tmp_path):
    _fail_on_second_image(monkeypatch)
    with pytest.raises(RuntimeError, match="second image"):
        client.post("/applications/new", data=_form(), files=_two_images())
    assert _counts() == (0, 0, 0)
    assert _files(tmp_path) == []


def test_create_with_invalid_second_image_writes_nothing(client, tmp_path):
    files = [("images", ("one.png", PNG, "image/png")), ("images", ("two.png", b"not an image", "image/png"))]
    response = client.post("/applications/new", data=_form(), files=files)
    assert response.status_code == 400
    assert _counts() == (0, 0, 0)
    assert _files(tmp_path) == []


def test_edit_failure_on_second_image_keeps_fields_and_writes_nothing(client, monkeypatch, tmp_path):
    app_id = create_application({**_form(), "salary_min": None, "salary_max": None, "location": None, "jd_url": None, "job_description": None, "notes": None})
    before = get_application(app_id)
    counts = _counts()
    _fail_on_second_image(monkeypatch)
    with pytest.raises(RuntimeError, match="second image"):
        client.post(f"/applications/{app_id}/edit", data=_form(company="ChangedCo", status="hr_screen", revision="0"), files=_two_images())
    assert get_application(app_id) == before
    assert _counts() == counts
    assert _files(tmp_path) == []


def test_edit_with_invalid_second_image_writes_nothing(client, tmp_path):
    app_id = create_application({**_form(), "salary_min": None, "salary_max": None, "location": None, "jd_url": None, "job_description": None, "notes": None})
    before = get_application(app_id)
    counts = _counts()
    files = [("images", ("one.png", PNG, "image/png")), ("images", ("two.png", b"not an image", "image/png"))]
    response = client.post(f"/applications/{app_id}/edit", data=_form(company="ChangedCo", revision="0"), files=files)
    assert response.status_code == 400
    assert get_application(app_id) == before
    assert _counts() == counts
    assert _files(tmp_path) == []


def test_capture_failure_on_image_row_leaves_no_row_event_or_file(client, monkeypatch, tmp_path):
    from app.routes import applications as routes

    def fail(*args, **kwargs):
        raise RuntimeError("injected capture failure")

    monkeypatch.setattr(routes, "insert_application_image", fail)
    with pytest.raises(RuntimeError, match="injected capture failure"):
        client.post("/applications/capture", data={"url": "https://example.com/job"}, files={"image": ("shot.png", PNG, "image/png")})
    assert _counts() == (0, 0, 0)
    assert _files(tmp_path) == []


def test_edit_saves_fields_and_images_together(client, tmp_path):
    app_id = create_application({**_form(), "salary_min": None, "salary_max": None, "location": None, "jd_url": None, "job_description": None, "notes": None})
    response = client.post(f"/applications/{app_id}/edit", data=_form(company="ChangedCo", revision="0"), files=_two_images())
    assert response.status_code == 303
    assert get_application(app_id)["company"] == "ChangedCo"
    assert len(list_application_images(app_id)) == 2
    assert len(_files(tmp_path)) == 2


def test_stale_edit_with_images_writes_nothing(client, tmp_path):
    app_id = create_application({**_form(), "salary_min": None, "salary_max": None, "location": None, "jd_url": None, "job_description": None, "notes": None})
    from app.queries import update_application
    update_application(app_id, {"notes": "elsewhere"})
    counts = _counts()
    response = client.post(f"/applications/{app_id}/edit", data=_form(company="ChangedCo", revision="0"), files=_two_images())
    assert response.status_code == 409
    assert get_application(app_id)["company"] == "AttachCo"
    assert _counts() == counts
    assert _files(tmp_path) == []


def _staged_token(html):
    return html.split('name="staged_images" value="', 1)[1].split('"', 1)[0]


def _created_id(response):
    return int(response.headers["location"].split("?", 1)[0].rsplit("/", 1)[-1])


def test_duplicate_warning_keeps_screenshots_for_the_confirming_save(client):
    create_application({**_form(), "salary_min": None, "salary_max": None, "location": None, "jd_url": None, "job_description": None, "notes": None})
    warning = client.post("/applications/new", data=_form(), files=_two_images())
    assert warning.status_code == 200
    assert "2 screenshots kept" in warning.text
    saved = client.post("/applications/new", data={**_form(), "duplicate_confirmed": "1", "staged_images": _staged_token(warning.text)})
    assert saved.status_code == 303
    assert sorted(image["original_filename"] for image in list_application_images(_created_id(saved))) == ["one.png", "two.png"]


def test_validation_error_keeps_screenshots_and_adds_new_ones(client):
    invalid = client.post("/applications/new", data=_form(company=""), files=_two_images())
    assert invalid.status_code == 400
    assert "2 screenshots kept" in invalid.text
    saved = client.post("/applications/new", data={**_form(), "staged_images": _staged_token(invalid.text)},
                        files=[("images", ("three.png", PNG + b"3", "image/png"))])
    assert sorted(image["original_filename"] for image in list_application_images(_created_id(saved))) == ["one.png", "three.png", "two.png"]
    # A token is used once.
    again = client.post("/applications/new", data={**_form(company="OtherCo"), "staged_images": _staged_token(invalid.text)})
    assert list_application_images(_created_id(again)) == []


def test_edit_validation_error_keeps_screenshots(client):
    app_id = _created_id(client.post("/applications/new", data=_form()))
    revision = get_application(app_id)["revision"]
    invalid = client.post(f"/applications/{app_id}/edit", data=_form(role_title="", revision=str(revision)), files=_two_images())
    assert invalid.status_code == 400
    assert "2 screenshots kept" in invalid.text
    saved = client.post(f"/applications/{app_id}/edit", data={**_form(revision=str(revision)), "staged_images": _staged_token(invalid.text)})
    assert saved.status_code == 303
    assert len(list_application_images(app_id)) == 2


def test_more_than_twenty_images_in_one_request_are_refused(client, tmp_path):
    images = [("images", (f"{index}.png", PNG + bytes([index]), "image/png")) for index in range(21)]
    response = client.post("/applications/new", data=_form(), files=images)
    assert response.status_code == 400
    assert "at most 20" in response.text
    assert _counts() == (0, 0, 0)
    assert _files(tmp_path) == []


def test_kept_screenshots_count_toward_the_limit(client):
    warning = client.post("/applications/new", data=_form(company=""), files=[("images", (f"{index}.png", PNG + bytes([index]), "image/png")) for index in range(15)])
    more = [("images", (f"more{index}.png", PNG + bytes([index]), "image/png")) for index in range(6)]
    response = client.post("/applications/new", data={**_form(), "staged_images": _staged_token(warning.text)}, files=more)
    assert response.status_code == 400
    assert _counts() == (0, 0, 0)


@pytest.mark.parametrize("route", ["/applications/new", "/applications/{id}/edit", "/applications/{id}/images"])
def test_html_routes_refuse_images_over_10_mb(client, tmp_path, route):
    app_id = create_application({**_form(company="BigCo"), "salary_min": None, "salary_max": None, "location": None, "jd_url": None, "job_description": None, "notes": None})
    counts = _counts()
    big = PNG + b"x" * (10 * 1024 * 1024)
    response = client.post(route.format(id=app_id), data=_form(revision="0"), files=[("images", ("big.png", big, "image/png"))])
    assert response.status_code == 400
    assert "10 MB" in response.text
    assert _counts() == counts
    assert _files(tmp_path) == []


def test_image_upload_is_read_only_up_to_the_limit():
    import asyncio
    from io import BytesIO
    from starlette.datastructures import UploadFile
    from fastapi import HTTPException
    from app.routes import applications as routes

    reads = []

    class RecordingUpload(UploadFile):
        async def read(self, size=-1):
            reads.append(size)
            return await super().read(size)

    upload = RecordingUpload(file=BytesIO(PNG + bytes(routes.MAX_IMAGE_BYTES + 100)), filename="big.png")
    with pytest.raises(HTTPException):
        asyncio.run(routes._prepare_application_images([upload]))
    assert reads == [routes.MAX_IMAGE_BYTES + 1]
