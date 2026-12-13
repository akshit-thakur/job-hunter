import re
from contextlib import closing
from urllib.parse import quote

import pytest

from app.db import get_connection
from app.queries import create_application, get_application, list_application_events, list_applications


def _data(**overrides):
    base = {
        "company": "ReviewCo", "role_title": "Engineer", "location": None,
        "work_mode": "remote", "source": "other", "jd_url": None,
        "salary_min": None, "salary_max": None, "status": "applied",
        "job_description": None, "applied_date": None, "notes": None,
    }
    return {**base, **overrides}


def _preview(client, csv_content, return_to=None):
    url = "/applications/import" + (f"?return_to={quote(return_to, safe='')}" if return_to else "")
    response = client.post(url, files={"file": ("applications.csv", csv_content, "text/csv")})
    assert response.status_code == 200, response.text
    token = re.search(r'name="token" value="([a-f0-9]+)"', response.text).group(1)
    return response, token


def _commit(client, token, **choices):
    return client.post("/applications/import/commit", data={"token": token, **{key: "on" for key in choices}})


@pytest.mark.parametrize("url_header", ["jd_url", "url", "job_url", "job_posting_url", "JD_URL", "Job_URL", " URL "])
def test_inferred_source_is_proposed_for_url_alias_columns(client, url_header):
    app_id = create_application(_data())
    preview, token = _preview(client, f"ID,Company,Role,{url_header}\n{app_id},ReviewCo,Engineer,https://www.linkedin.com/jobs/view/1\n")
    assert "update" in preview.text
    assert "jd_url: empty → https://www.linkedin.com/jobs/view/1" in preview.text
    assert "source: other → linkedin" in preview.text
    assert 'name="replace_2_source"' in preview.text
    assert _commit(client, token).status_code == 303
    application = get_application(app_id)
    assert application["jd_url"] == "https://www.linkedin.com/jobs/view/1"
    assert application["source"] == "other"


def test_case_variant_identity_headers_match_existing_application(client):
    app_id = create_application(_data(company="CaseCo", role_title="Analyst"))
    preview, token = _preview(client, "COMPANY,Title,Location\ncaseco,ANALYST,Pune\n")
    assert "<td>update</td>" in preview.text
    _commit(client, token)
    assert get_application(app_id)["location"] == "Pune"
    assert len(list_applications(search="CaseCo")) == 1


def test_approving_inferred_source_stores_previewed_value(client):
    app_id = create_application(_data())
    _, token = _preview(client, f"id,company,role_title,job_url\n{app_id},ReviewCo,Engineer,https://linkedin.com/jobs/2\n")
    _commit(client, token, replace_2_source=True)
    assert get_application(app_id)["source"] == "linkedin"


def test_existing_specific_source_needs_explicit_approval(client):
    app_id = create_application(_data(source="referral", jd_url="https://careers.example.com/1"))
    preview, token = _preview(client, f"id,company,role_title,source\n{app_id},ReviewCo,Engineer,linkedin\n")
    assert "source: referral → linkedin" in preview.text
    _commit(client, token)
    assert get_application(app_id)["source"] == "referral"
    _, token = _preview(client, f"id,company,role_title,source\n{app_id},ReviewCo,Engineer,linkedin\n")
    _commit(client, token, replace_2_source=True)
    assert get_application(app_id)["source"] == "linkedin"


def test_new_application_with_only_url_shows_and_stores_inferred_source(client):
    preview, token = _preview(client, "company,role_title,url\nFreshCo,Engineer,https://in.indeed.com/viewjob?jk=9\n")
    assert "source: empty → indeed" in preview.text
    _commit(client, token)
    assert list_applications(search="FreshCo")[0]["source"] == "indeed"


def _declined_url_setup(client):
    app_id = create_application(_data(jd_url="https://careers.example.com/1"))
    preview, token = _preview(client, f"id,company,role_title,url\n{app_id},ReviewCo,Engineer,https://www.linkedin.com/jobs/view/3\n")
    assert 'name="replace_2_jd_url"' in preview.text
    assert 'name="replace_2_source"' in preview.text
    assert "applied only if the jd_url replacement is approved too" in preview.text
    return app_id, token


def test_declined_url_replacement_does_not_apply_inferred_source(client):
    app_id, token = _declined_url_setup(client)
    response = _commit(client, token)
    assert "imported_not_applied" not in response.headers["location"]
    application = get_application(app_id)
    assert application["jd_url"] == "https://careers.example.com/1"
    assert application["source"] == "other"


def test_approved_source_with_declined_url_is_kept_and_reported(client):
    app_id, token = _declined_url_setup(client)
    response = _commit(client, token, replace_2_source=True)
    assert "imported_not_applied=1" in response.headers["location"]
    application = get_application(app_id)
    assert application["jd_url"] == "https://careers.example.com/1"
    assert application["source"] == "other"
    banner = client.get(response.headers["location"]).text
    assert "1 proposed change was not applied because the job URL replacement it was inferred from was declined." in banner
    with closing(get_connection()) as conn:
        result = conn.execute("select result_json from import_operations where token = ?", (token,)).fetchone()[0]
    assert "source kept as other" in result


def test_approving_url_and_source_together_applies_both(client):
    app_id, token = _declined_url_setup(client)
    _commit(client, token, replace_2_jd_url=True, replace_2_source=True)
    application = get_application(app_id)
    assert application["jd_url"] == "https://www.linkedin.com/jobs/view/3"
    assert application["source"] == "linkedin"


def test_notes_only_import_does_not_infer_source_from_stored_url(client):
    app_id = create_application(_data(jd_url="https://www.linkedin.com/jobs/view/4"))
    preview, token = _preview(client, f"id,company,role_title,location\n{app_id},ReviewCo,Engineer,Remote\n")
    assert "source:" not in preview.text
    _commit(client, token)
    application = get_application(app_id)
    assert application["location"] == "Remote"
    assert application["source"] == "other"


@pytest.mark.parametrize("approve,expected", [(False, "existing note"), (True, "incoming note")])
def test_notes_replacement_checkbox(client, approve, expected):
    app_id = create_application(_data(notes="existing note"))
    preview, token = _preview(client, f"id,company,role_title,notes\n{app_id},ReviewCo,Engineer,incoming note\n")
    assert "notes: existing note → incoming note" in preview.text
    assert 'name="replace_2_notes"' in preview.text
    _commit(client, token, **({"replace_2_notes": True} if approve else {}))
    assert get_application(app_id)["notes"] == expected


def test_retry_after_cache_loss_returns_durable_result_without_new_writes(client):
    from app.routes import applications as routes
    app_id = create_application(_data(notes="before"))
    _, token = _preview(client, f"id,company,role_title,location\n{app_id},ReviewCo,Engineer,Pune\n,NewRetryCo,Engineer,Delhi\n")
    first = _commit(client, token)
    assert first.status_code == 303
    events_before = len(list_application_events(app_id))
    count_before = len(list_applications(visibility="all"))
    routes._IMPORT_PREVIEWS.clear()
    routes._IMPORT_COMPLETIONS.clear()
    second = _commit(client, token)
    assert second.status_code == 303
    assert second.headers["location"] == first.headers["location"]
    assert len(list_application_events(app_id)) == events_before
    assert len(list_applications(visibility="all")) == count_before
    assert len(list_applications(search="NewRetryCo")) == 1


def test_cancel_returns_to_original_filtered_list_and_invalidates_token(client):
    return_to = "/applications?status=applied&sort=company_asc"
    preview, token = _preview(client, "company,role_title\nCancelCo,Engineer\n", return_to=return_to)
    assert client.get(f"/applications/import/cancel/{token}").status_code == 405
    assert f'action="/applications/import/cancel/{token}"' in preview.text
    response = client.post(f"/applications/import/cancel/{token}")
    assert response.status_code == 303
    assert response.headers["location"] == return_to
    with closing(get_connection()) as conn:
        assert conn.execute("select status from import_operations where token = ?", (token,)).fetchone()[0] == "cancelled"
    assert _commit(client, token).status_code == 400
    assert list_applications(search="CancelCo") == []


def test_error_rows_are_counted_separately_from_skipped(client):
    preview, token = _preview(client, "company,role_title,status\nGoodCo,Engineer,applied\n,Missing Company,applied\nBadStatusCo,Engineer,bogus\nSkipMeCo,Engineer,applied\n")
    assert "2 row(s) with errors" in preview.text
    response = _commit(client, token, skip_row_5=True)
    location = response.headers["location"]
    assert "imported_created=1" in location
    assert "imported_skipped=1" in location
    assert "imported_errors=2" in location
    assert "<strong>2</strong> with errors." in client.get(location).text


def test_created_rows_keep_inactive_at_but_updates_ignore_it(client):
    app_id = create_application(_data())
    preview, token = _preview(
        client,
        "id,company,role_title,inactive_at\n"
        f"{app_id},ReviewCo,Engineer,2026-10-01T10:00:00+05:30\n"
        ",ArchivedCo,Analyst,2026-09-01T10:00:00+05:30\n",
    )
    assert "inactive_at: empty → 2026-09-01T10:00:00+05:30" in preview.text
    assert _commit(client, token).status_code == 303
    assert get_application(app_id)["inactive_at"] is None
    archived = [row for row in list_applications(visibility="inactive") if row["company"] == "ArchivedCo"]
    assert [row["inactive_at"] for row in archived] == ["2026-09-01T10:00:00+05:30"]


@pytest.mark.parametrize("value", ["false", "no", "yesterday", "20260901", "2026-13-01", "2026-09-01T10:00:00", "2026-09-01 10:00:00+05:30", "2026-09-01 10:00"])
def test_non_timestamp_inactive_at_is_a_row_error(client, value):
    preview, token = _preview(client, f"company,role_title,inactive_at\nHiddenCo,Engineer,{value}\nShownCo,Engineer,\n")
    assert "inactive_at must be an ISO date or timestamp" in preview.text
    assert "1 row(s) with errors" in preview.text
    assert "imported_errors=1" in _commit(client, token).headers["location"]
    assert list_applications(search="HiddenCo", visibility="all") == []
    assert len(list_applications(search="ShownCo")) == 1


@pytest.mark.parametrize("value", ["2026-09-01", "2026-09-01T10:00:00+05:30", "2026-09-01T10:00:00Z", "2026-09-01T10:00:00.123+05:30"])
def test_iso_inactive_at_is_accepted(client, value):
    _, token = _preview(client, f"company,role_title,inactive_at\nArchivedCo,Engineer,{value}\n")
    _commit(client, token)
    assert [row["inactive_at"] for row in list_applications(visibility="inactive")] == [value]


def test_import_over_row_limit_is_refused_whole(client):
    content = "company,role_title\n" + "".join(f"LimitCo{index},Engineer\n" for index in range(10001))
    response = client.post("/applications/import", files={"file": ("big.csv", content, "text/csv")})
    assert response.status_code == 400
    assert "10,000-row limit" in response.text
    assert list_applications(search="LimitCo") == []


def test_long_job_description_from_own_export_reimports(client):
    long_text = "x" * 200_000
    _, token = _preview(client, f"company,role_title,job_description\nLongCo,Engineer,{long_text}\n")
    assert _commit(client, token).status_code == 303
    assert list_applications(search="LongCo")[0]["job_description"] == long_text


def test_unreadable_csv_is_a_400_not_a_500(client):
    # A cell over the field size limit (lowered here to keep the test small).
    import app.queries as queries
    try:
        queries.csv.field_size_limit(1000)
        response = client.post("/applications/import", files={"file": ("bad.csv", f"company,role_title\nBadCo,{'y' * 2000}\n", "text/csv")})
    finally:
        queries.csv.field_size_limit(10 * 1024 * 1024)
    assert response.status_code == 400
    assert "could not be read" in response.text


def test_malformed_commit_form_makes_no_backup(client, tmp_path):
    _, token = _preview(client, "company,role_title\nFormCo,Engineer\n")
    response = client.post("/applications/import/commit", data={"token": token, "skip_row_x": "on"})
    assert response.status_code == 400
    assert not list((tmp_path / "backups").glob("*.zip"))
    assert list_applications(search="FormCo") == []


def test_reimporting_unchanged_rows_writes_nothing(client):
    app_id = create_application(_data(location="Pune"))
    before = get_application(app_id)
    _, token = _preview(client, f"id,company,role_title,location\n{app_id},ReviewCo,Engineer,Pune\n")
    response = _commit(client, token)
    assert "imported_updated=0" in response.headers["location"]
    assert "imported_skipped=1" in response.headers["location"]
    after = get_application(app_id)
    assert (after["updated_at"], after["revision"]) == (before["updated_at"], before["revision"])


def _preview_json(client, payload):
    import json
    response = client.post("/applications/import", files={"file": ("applications.json", json.dumps(payload), "application/json")})
    assert response.status_code == 200, response.text
    return response, re.search(r'name="token" value="([a-f0-9]+)"', response.text).group(1)


def test_json_with_this_apps_field_names_round_trips_url_and_notes(client):
    _, token = _preview_json(client, [{
        "company": "OwnShapeCo", "role_title": "Engineer", "jd_url": "https://jobs.lever.co/own/1",
        "notes": "my own note", "status": "hr_screen", "salary_min": 100, "salary_max": 200,
        "location": "Pune", "work_mode": "hybrid", "applied_date": "2026-10-01", "job_description": "Build things",
    }, {
        "company": "AliasCo", "role": "Analyst", "url": "https://example.com/job", "notes": "alias note",
    }])
    assert _commit(client, token).status_code == 303
    own = list_applications(search="OwnShapeCo")[0]
    assert own["jd_url"] == "https://jobs.lever.co/own/1"
    assert own["notes"] == "my own note"
    assert (own["status"], own["salary_min"], own["salary_max"], own["work_mode"]) == ("hr_screen", 100, 200, "hybrid")
    assert own["source"] == "company_portal"
    alias = list_applications(search="AliasCo")[0]
    assert (alias["role_title"], alias["jd_url"], alias["notes"]) == ("Analyst", "https://example.com/job", "alias note")


def test_json_export_shape_updates_by_id_and_keeps_inactivity_for_new_rows(client):
    app_id = create_application(_data(company="IdCo"))
    _, token = _preview_json(client, [
        {"id": app_id, "company": "IdCo", "role_title": "Engineer", "location": "Delhi"},
        {"company": "GoneCo", "role_title": "Engineer", "inactive_at": "2026-09-01T10:00:00+05:30"},
    ])
    assert _commit(client, token).status_code == 303
    assert get_application(app_id)["location"] == "Delhi"
    assert [row["company"] for row in list_applications(visibility="inactive")] == ["GoneCo"]


def test_json_scraper_metadata_is_appended_to_provided_notes(client):
    _, token = _preview_json(client, {
        "title": "Data Engineer", "company": "ScrapeCo", "notes": "met recruiter",
        "job_id": "42", "status": "No longer accepting applications",
        "job_url": "https://www.linkedin.com/jobs/view/42/",
    })
    assert _commit(client, token).status_code == 303
    row = list_applications(search="ScrapeCo")[0]
    assert row["notes"].splitlines() == ["met recruiter", "Job ID: 42", "Original status: No longer accepting applications"]
    assert (row["role_title"], row["status"], row["source"]) == ("Data Engineer", "closed", "linkedin")


def test_json_unknown_own_work_mode_is_reported(client):
    response, _ = _preview_json(client, {"company": "ModeCo", "role_title": "Engineer", "work_mode": "moon"})
    assert "Work mode is invalid" in response.text


def test_update_by_id_and_create_with_inferred_source(client):
    app_id = create_application(_data(company="ImportCo", role_title="Old", status="saved", source="other"))
    _, token = _preview(
        client,
        "id,company,role_title,status,jd_url,work_mode,notes,job_description\n"
        f"{app_id},ImportCo,Old,applied,https://linkedin.com/jobs/1,remote,Updated,\n"
        ",NewCo,Engineer,applied,https://jobs.lever.co/new/1,hybrid,Imported,Build FastAPI services\n",
    )
    response = _commit(client, token, replace_2_status=True, replace_2_source=True, replace_2_work_mode=True)
    assert "imported_created=1" in response.headers["location"]
    assert "imported_updated=1" in response.headers["location"]
    updated = get_application(app_id)
    assert (updated["status"], updated["source"], updated["notes"]) == ("applied", "linkedin", "Updated")
    created = list_applications(search="NewCo")[0]
    assert (created["source"], created["job_description"]) == ("company_portal", "Build FastAPI services")


def test_explicit_id_that_disagrees_with_company_is_a_row_error(client):
    app_id = create_application(_data(company="IdentityCo"))
    preview, token = _preview(client, f"id,company,role_title,status\n{app_id},OtherCo,Engineer,applied\n")
    assert "explicit id does not match company" in preview.text
    _commit(client, token)
    assert get_application(app_id)["company"] == "IdentityCo"


def test_second_row_for_the_same_application_is_a_row_error(client):
    app_id = create_application(_data(company="DuplicateTargetCo"))
    preview, token = _preview(
        client,
        "id,company,role_title,notes\n"
        f"{app_id},DuplicateTargetCo,Engineer,first\n"
        f"{app_id},DuplicateTargetCo,Engineer,second\n",
    )
    assert "duplicate target application" in preview.text
    _commit(client, token)
    assert get_application(app_id)["notes"] == "first"


def test_json_linkedin_scraper_shape(client):
    _, token = _preview_json(client, {
        "job_id": "4409004132",
        "title": "AI Data EngineerMultiBank Group",
        "company": None,
        "location": "Bengaluru",
        "status": "No longer accepting applications",
        "timestamp": "Applied 3mo ago",
        "job_url": "https://www.linkedin.com/jobs/view/4409004132/",
        "description": "Own data pipelines and analytics models.",
        "scraped_at": "2026-08-15T22:46:35.675Z",
    })
    _commit(client, token)
    row = list_applications(search="MultiBank")[0]
    assert (row["company"], row["role_title"], row["location"]) == ("MultiBank Group", "AI Data Engineer", "Bengaluru")
    assert (row["status"], row["source"]) == ("closed", "linkedin")
    assert row["job_description"] == "Own data pipelines and analytics models."
    assert "No longer accepting applications" in row["notes"]


def test_json_array_with_company_in_title(client):
    _, token = _preview_json(client, [{
        "title": "Backend Engineer - ArrayCo", "company": None,
        "job_url": "https://jobs.ashbyhq.com/array/1", "timestamp": "Applied today",
    }])
    _commit(client, token)
    row = list_applications(search="ArrayCo")[0]
    assert (row["company"], row["role_title"], row["source"], row["status"]) == ("ArrayCo", "Backend Engineer", "company_portal", "applied")


def test_json_newer_linkedin_structure(client):
    _, token = _preview_json(client, {
        "job_id": "4416993718", "title": "AI Data Engineer", "company": "Influur",
        "location": "Greater Delhi Area", "work_type": "Remote", "status": "Closed",
        "applied_date": "2026-06-15", "job_url": "https://www.linkedin.com/jobs/view/4416993718/",
        "scraped_at": "2026-08-15T22:53:22.525Z",
    })
    _commit(client, token)
    row = list_applications(search="Influur")[0]
    assert (row["role_title"], row["location"], row["work_mode"]) == ("AI Data Engineer", "Greater Delhi Area", "remote")
    assert (row["status"], row["applied_date"], row["source"]) == ("closed", "2026-06-15", "linkedin")
    # "Closed" is one of this app's statuses, so it is stored, not noted.
    assert "Original status" not in row["notes"]


def test_p3_update_row_with_non_timestamp_inactive_at_is_refused(client):
    app_id = create_application(_data())
    preview, _ = _preview(client, f"id,company,role_title,notes,inactive_at\n{app_id},ReviewCo,Engineer,changed,false\n")
    assert "Row 2: inactive_at must be an ISO date or timestamp" in preview.text
    assert "<td>update</td>" not in preview.text


def test_p4_display_label_spellings_are_accepted(client):
    _, token = _preview(client, "company,role_title,status,source,work_mode\nLabelCo,One,HR Screen,LinkedIn,Remote\nLabelCo,Two,Tech Round,Company Site,remote\n")
    _commit(client, token)
    rows = {row["role_title"]: row for row in list_applications(search="LabelCo")}
    assert (rows["One"]["status"], rows["One"]["source"], rows["One"]["work_mode"]) == ("hr_screen", "linkedin", "remote")
    assert (rows["Two"]["status"], rows["Two"]["source"], rows["Two"]["work_mode"]) == ("tech_round", "company_site", "remote")


def test_p5_salary_with_commas_is_accepted(client):
    _, token = _preview(client, 'company,role_title,salary_min,salary_max\nPayCo,Engineer,"1,200,000","1,500,000.50"\n')
    _commit(client, token)
    row = list_applications(search="PayCo")[0]
    assert (row["salary_min"], row["salary_max"]) == (1200000, 1500000.5)


def test_p6_id_zero_means_no_id_and_matches_company_and_role(client):
    app_id = create_application(_data(company="ZeroCo"))
    preview, token = _preview(client, "id,company,role_title,location\n0,ZeroCo,Engineer,Pune\n0,FreshCo,Engineer,\n")
    assert "explicit id" not in preview.text
    _commit(client, token)
    assert get_application(app_id)["location"] == "Pune"
    assert len(list_applications(search="FreshCo")) == 1


def test_p8_created_inactive_row_gets_a_deactivated_event_at_its_time(client):
    _, token = _preview(client, "company,role_title,status,inactive_at\nGoneCo,Engineer,applied,2026-09-01T10:00:00+05:30\n")
    _commit(client, token)
    row = list_applications(search="GoneCo", visibility="inactive")[0]
    events = list_application_events(row["id"])
    assert [(e["event_type"], e["occurred_at"]) for e in events if e["event_type"] == "deactivated"] == [("deactivated", "2026-09-01T10:00:00+05:30")]


def test_p9_duplicate_check_trims_spaces(client):
    create_application(_data(company="Acme", role_title="Dev"))
    response = client.post("/applications/new", data={"company": "  Acme ", "role_title": " Dev ", "status": "saved", "source": "other", "work_mode": "remote"})
    assert response.status_code == 200
    assert "A possible duplicate exists" in response.text
    assert len(list_applications(search="Acme")) == 1
