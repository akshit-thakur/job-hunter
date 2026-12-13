
from app.queries import (
    create_application,
    bulk_update_application_fields,
    create_application_event,
    get_application,
    infer_source_from_url,
    ist_today,
    list_application_events,
    list_applications,
    update_application,
    dashboard_metrics,
    latest_applications,
)


def _app_data(**overrides):
    base = {
        "company": "Acme",
        "role_title": "Engineer",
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


def test_create_and_get_application(tmp_db):
    app_id = create_application(_app_data(company="TestCo", role_title="Dev"))
    result = get_application(app_id)
    assert result["company"] == "TestCo"
    assert result["role_title"] == "Dev"
    assert result["status"] == "saved"
    assert result["created_at"] is not None
    assert result["updated_at"] is not None

    events = list_application_events(app_id)
    assert len(events) == 1
    assert events[0]["event_type"] == "created"


def test_create_application_logs_applied_event(tmp_db):
    app_id = create_application(
        _app_data(status="applied", applied_date="2026-08-01", notes="Applied online")
    )
    events = list_application_events(app_id)
    assert events[0]["event_type"] == "applied"
    assert events[0]["occurred_at"] == "2026-08-01"
    assert events[0]["note"] == "Applied online"


def test_update_application(tmp_db):
    app_id = create_application(_app_data())
    update_application(
        app_id,
        {
            "status": "applied",
            "notes": "Updated",
            "job_description": "Python backend role.",
        },
    )
    result = get_application(app_id)
    assert result["status"] == "applied"
    assert result["notes"] == "Updated"
    assert result["job_description"] == "Python backend role."
    assert result["company"] == "Acme"

    events = list_application_events(app_id)
    assert [event["event_type"] for event in events][:2] == [
        "note_added",
        "status_changed",
    ]
    assert events[1]["metadata"] == {
        "from_status": "saved",
        "to_status": "applied",
    }


def test_create_application_event_validates_application_and_type(tmp_db):
    app_id = create_application(_app_data())
    event_id = create_application_event(app_id, "reply_received", note="Recruiter replied")
    assert event_id >= 1
    assert list_application_events(app_id)[0]["note"] == "Recruiter replied"

    try:
        create_application_event(app_id, "bad_type")
    except ValueError as exc:
        assert "Event type is invalid" in str(exc)
    else:
        raise AssertionError("Expected ValueError for invalid event type")


def test_update_missing_application_raises(tmp_db):
    try:
        update_application(99999, {"status": "applied"})
    except ValueError as exc:
        assert "Application 99999" in str(exc)
    else:
        raise AssertionError("Expected ValueError for missing application")


def test_update_application_rejects_unknown_fields(tmp_db):
    app_id = create_application(_app_data())
    try:
        update_application(app_id, {"status = 'offer' --": "applied"})
    except ValueError as exc:
        assert "Unsupported application fields" in str(exc)
    else:
        raise AssertionError("Expected ValueError for unsupported application field")


def test_bulk_update_changes_only_status_source_and_work_mode(tmp_db):
    first = create_application(_app_data(company="First", notes="Keep this"))
    second = create_application(_app_data(company="Second", notes="Keep that"))
    bulk_update_application_fields(
        [first, second],
        {"status": "closed", "source": "upwork", "work_mode": "freelance"},
    )
    for application_id, notes in ((first, "Keep this"), (second, "Keep that")):
        application = get_application(application_id)
        assert application["status"] == "closed"
        assert application["source"] == "upwork"
        assert application["work_mode"] == "freelance"
        assert application["notes"] == notes


def test_bulk_update_leaves_rows_that_already_match_alone(tmp_db):
    unchanged = create_application(_app_data(company="Same", status="closed", source="upwork"))
    changed = create_application(_app_data(company="Other", status="applied", source="upwork"))
    before = get_application(unchanged)
    bulk_update_application_fields([unchanged, changed], {"status": "closed", "source": "upwork"})
    after = get_application(unchanged)
    assert (after["updated_at"], after["revision"]) == (before["updated_at"], before["revision"])
    assert [event["event_type"] for event in list_application_events(unchanged)] == ["created"]
    assert get_application(changed)["revision"] == 1


def test_list_applications_status_filter(tmp_db):
    create_application(_app_data(status="saved"))
    create_application(_app_data(status="applied"))
    create_application(_app_data(status="rejected"))

    applied = list_applications(status="applied")
    assert len(applied) == 1
    assert applied[0]["status"] == "applied"


def test_list_applications_source_filter(tmp_db):
    create_application(_app_data(source="linkedin"))
    create_application(_app_data(source="job_board"))
    create_application(_app_data(source="referral"))

    job_board = list_applications(source="job_board")
    assert len(job_board) == 1
    assert job_board[0]["source"] == "job_board"


def test_list_applications_work_mode_filter(tmp_db):
    create_application(_app_data(work_mode="remote"))
    create_application(_app_data(work_mode="onsite"))

    remote = list_applications(work_mode="remote")
    assert len(remote) == 1 and remote[0]["work_mode"] == "remote"


def test_list_applications_searches_location_and_sorts(tmp_db):
    create_application(_app_data(company="Zulu", location="Bangalore"))
    create_application(_app_data(company="Alpha", location="Remote"))

    remote = list_applications(search="Bangalore")
    assert len(remote) == 1 and remote[0]["company"] == "Zulu"

    alphabetical = list_applications(sort="company_asc")
    assert [row["company"] for row in alphabetical] == ["Alpha", "Zulu"]


def test_dashboard_metrics_submitted_this_week(tmp_db, monkeypatch):
    import app.queries as queries
    from datetime import datetime
    from app.config import IST
    monkeypatch.setattr(queries, "ist_now", lambda: datetime(2026, 10, 28, 12, 0, tzinfo=IST))
    today = ist_today().isoformat()
    create_application(_app_data(applied_date=today, status="applied"))
    create_application(_app_data(applied_date=today, status="applied"))
    m = dashboard_metrics()
    assert m["submitted_this_week"] == 2
    assert m["total_applications"] == 2


def test_dashboard_metrics_count_closed_applications(tmp_db):
    create_application(_app_data(status="closed"))
    create_application(_app_data(status="rejected"))
    create_application(_app_data(status="applied"))
    metrics = dashboard_metrics()
    assert metrics["closed_applications"] == 1


def test_latest_applications_only_includes_active_statuses(tmp_db):
    create_application(_app_data(company="ActiveRecent", status="applied"))
    create_application(_app_data(company="ClosedRecent", status="closed"))
    create_application(_app_data(company="RejectedRecent", status="rejected"))
    create_application(_app_data(company="WithdrawnRecent", status="withdrawn"))

    companies = {item["company"] for item in latest_applications()}

    assert "ActiveRecent" in companies
    assert not {"ClosedRecent", "RejectedRecent", "WithdrawnRecent"} & companies


def test_default_application_sort_is_applied_status_then_oldest_updated(tmp_db):
    create_application(_app_data(company="Later", applied_date="2026-08-02", status="saved"))
    create_application(_app_data(company="Earlier", applied_date="2026-08-01", status="applied"))
    rows = list_applications()
    assert [row["company"] for row in rows] == ["Later", "Earlier"]

    invalid_sort = list_applications(sort="not-a-sort")
    assert [row["company"] for row in invalid_sort] == ["Later", "Earlier"]


def test_dashboard_metrics_include_location_and_work_mode_breakdowns(tmp_db):
    create_application(_app_data(location="Bangalore", work_mode="hybrid"))
    create_application(_app_data(location="Bangalore", work_mode="remote"))
    metrics = dashboard_metrics()

    assert {row["label"]: row["count"] for row in metrics["location_breakdown"]} == {
        "Bangalore": 2
    }
    assert {row["label"]: row["count"] for row in metrics["work_mode_breakdown"]} == {
        "hybrid": 1,
        "remote": 1,
    }


def test_dashboard_metrics_exclude_freelance_and_unknown_values(tmp_db):
    create_application(_app_data(company="Tracked", location="Bangalore", work_mode="remote"))
    create_application(_app_data(company="Freelance", location="Remote", work_mode="freelance"))
    create_application(_app_data(company="Unknown", location=None, work_mode="unknown"))
    metrics = dashboard_metrics()

    assert metrics["total_applications"] == 2
    assert metrics["active_applications"] == 2
    assert metrics["location_breakdown"] == [{"label": "Bangalore", "count": 1}]
    assert metrics["work_mode_breakdown"] == [{"label": "remote", "count": 1}]


def test_application_options_include_closed_freelance_and_new_sources(tmp_db):
    from app.models import SOURCES, STATUSES, WORK_MODES

    assert "closed" in STATUSES
    assert "freelance" in WORK_MODES
    assert {"naukri", "indeed", "company_portal", "upwork", "network"}.issubset(SOURCES)


def test_infer_source_from_url():
    assert infer_source_from_url("https://www.linkedin.com/jobs/view/1") == "linkedin"
    assert infer_source_from_url("https://jobs.lever.co/acme/123") == "company_portal"
    assert infer_source_from_url("https://careers.example.com/jobs/123") == "company_site"
    assert infer_source_from_url(None) is None
