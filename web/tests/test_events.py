import json
from contextlib import closing

import pytest

from app.db import get_connection
from app.models import SYSTEM_EVENT_TYPES
from app.queries import (
    create_application,
    create_application_event,
    delete_application,
    delete_application_image,
    list_application_events,
    list_application_images,
    reactivate_application,
    reactivate_application_image,
    update_application,
)

PNG = b"\x89PNG\r\n\x1a\n"


def _data(**overrides):
    base = {
        "company": "EventCo", "role_title": "Engineer", "location": None,
        "work_mode": "remote", "source": "linkedin", "jd_url": None,
        "salary_min": None, "salary_max": None, "status": "saved",
        "job_description": None, "applied_date": None, "notes": None,
    }
    return {**base, **overrides}


def _raw_events(application_id):
    with closing(get_connection()) as conn:
        return [tuple(row) for row in conn.execute(
            "select event_type, note, metadata_json from application_events where application_id = ? order by id",
            (application_id,),
        )]


def test_deactivate_and_reactivate_write_typed_events_once(tmp_db):
    app_id = create_application(_data())
    delete_application(app_id)
    delete_application(app_id)
    reactivate_application(app_id)
    reactivate_application(app_id)
    assert _raw_events(app_id)[1:] == [("deactivated", None, None), ("reactivated", None, None)]


def test_image_events_record_filename_and_image_id(client, tmp_db):
    app_id = create_application(_data())
    upload = client.post(f"/applications/{app_id}/images", files={"images": ("posting.png", PNG, "image/png")})
    assert upload.status_code == 303
    image_id = list_application_images(app_id)[0]["id"]
    delete_application_image(image_id)
    delete_application_image(image_id)
    reactivate_application_image(image_id)
    reactivate_application_image(image_id)
    metadata = f'{{"image_id":{image_id}}}'
    assert _raw_events(app_id)[1:] == [
        ("image_added", "posting.png", metadata),
        ("image_deactivated", "posting.png", metadata),
        ("image_reactivated", "posting.png", metadata),
    ]


def test_status_change_metadata_is_compact_sorted_json(tmp_db):
    app_id = create_application(_data())
    update_application(app_id, {"status": "applied"})
    assert _raw_events(app_id)[-1] == ("status_changed", None, '{"from_status":"saved","to_status":"applied"}')


def test_detail_page_labels_and_legacy_rows(client, tmp_db):
    app_id = create_application(_data())
    update_application(app_id, {"status": "applied"})
    client.post(f"/applications/{app_id}/images", files={"images": ("posting.png", PNG, "image/png")})
    image_id = list_application_images(app_id)[0]["id"]
    client.post(f"/applications/{app_id}/images/{image_id}/delete")
    client.post(f"/applications/{app_id}/images/{image_id}/reactivate")
    client.post(f"/applications/{app_id}/delete")
    client.post(f"/applications/{app_id}/reactivate")
    with closing(get_connection()) as conn:
        for event_type, note in (("note_added", "Marked application inactive"), ("resume_sent", None)):
            conn.execute(
                "insert into application_events (application_id, event_type, occurred_at, note, created_at) values (?, ?, '2026-01-01', ?, '2026-01-01')",
                (app_id, event_type, note),
            )
        conn.commit()
    page = client.get(f"/applications/{app_id}").text
    for label in ("Created", "Status changed", "Deactivated", "Reactivated", "Screenshot added", "Screenshot deactivated", "Screenshot reactivated", "Note Added", "Resume Sent"):
        assert f"<span>{label}</span>" in page
    assert "Marked application inactive" in page


def test_app_written_types_are_not_manual_activities(client, tmp_db):
    app_id = create_application(_data())
    page = client.get(f"/applications/{app_id}").text
    dropdown = page.split('id="event_type"', 1)[1].split("</select>", 1)[0]
    assert 'value="follow_up_sent"' in dropdown
    for event_type in SYSTEM_EVENT_TYPES:
        assert f'value="{event_type}"' not in dropdown
        response = client.post(f"/applications/{app_id}/events", data={"event_type": event_type, "note": "x"})
        assert response.status_code == 400
        with pytest.raises(ValueError, match="Event type is invalid"):
            create_application_event(app_id, event_type)
    assert [event["event_type"] for event in list_application_events(app_id)] == ["created"]
