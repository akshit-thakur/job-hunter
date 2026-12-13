import pytest

from app.queries import create_application, infer_source_from_url, list_applications, normalize_application_form


def _app_data(**overrides):
    base = {
        "company": "Acme", "role_title": "Engineer", "location": None, "work_mode": "remote",
        "source": "linkedin", "jd_url": None, "salary_min": None, "salary_max": None,
        "status": "saved", "job_description": None, "applied_date": None, "notes": None,
    }
    return {**base, **overrides}


def _form(**overrides):
    base = {"company": "Acme", "role_title": "Engineer", "status": "applied", "work_mode": "remote", "source": "linkedin"}
    return {**base, **overrides}


@pytest.mark.parametrize("value", ["nan", "NaN", "inf", "-inf", "Infinity", "1e999"])
def test_non_finite_salary_is_rejected(value):
    data, errors = normalize_application_form(_form(salary_min=value))
    assert "Minimum salary must be a finite number." in errors
    assert data["salary_min"] is None


def test_negative_salary_is_rejected():
    _, errors = normalize_application_form(_form(salary_max="-1"))
    assert errors == ["Maximum salary must not be negative."]


def test_zero_and_positive_salaries_are_accepted():
    data, errors = normalize_application_form(_form(salary_min="0", salary_max="1500000.5"))
    assert errors == []
    assert (data["salary_min"], data["salary_max"]) == (0.0, 1500000.5)


@pytest.mark.parametrize("value", ["20261027", "2026-W43-2", "2026-10-27T10:00", "27/10/2026", "2026-02-30"])
def test_applied_date_must_be_plain_iso_date(value):
    data, errors = normalize_application_form(_form(applied_date=value))
    assert errors == ["Applied date must be YYYY-MM-DD."]
    assert data["applied_date"] is None


def test_applied_date_is_stored_as_yyyy_mm_dd():
    data, errors = normalize_application_form(_form(applied_date=" 2026-10-27 "))
    assert (data["applied_date"], errors) == ("2026-10-27", [])


def test_import_with_non_standard_date_is_a_row_error(client):
    import re
    response = client.post("/applications/import", files={"file": ("in.csv", "company,role_title,applied_date\nDateCo,Engineer,20261027\n", "text/csv")})
    assert "Applied date must be YYYY-MM-DD." in response.text
    token = re.search(r'name="token" value="([a-f0-9]+)"', response.text).group(1)
    client.post("/applications/import/commit", data={"token": token})
    assert list_applications(search="DateCo") == []


def test_form_shows_salary_error_and_saves_nothing(client):
    response = client.post("/applications/new", data={**_form(), "salary_min": "nan"})
    assert response.status_code == 400
    assert "Minimum salary must be a finite number." in response.text
    assert list_applications(visibility="all") == []


def test_upwork_urls_infer_upwork():
    assert infer_source_from_url("https://www.upwork.com/jobs/~01abc") == "upwork"
    assert infer_source_from_url("https://community.upwork.com/x") == "upwork"
    data, _ = normalize_application_form(_form(source="other", jd_url="https://www.upwork.com/jobs/~01abc"))
    assert data["source"] == "upwork"


@pytest.mark.parametrize("search,expected", [
    ("100%", ["100% Remote"]),
    ("a_b", ["a_b Labs"]),
    ("C:\\dev", ["C:\\dev Tools"]),
    ("%", ["100% Remote"]),
    ("_", ["a_b Labs"]),
])
def test_search_treats_like_wildcards_literally(tmp_db, search, expected):
    for company in ("100% Remote", "1000 Remote", "a_b Labs", "axb Labs", "C:\\dev Tools", "C:dev Tools"):
        create_application(_app_data(company=company))
    assert [row["company"] for row in list_applications(search=search)] == expected


def test_only_http_job_links_are_clickable(client, tmp_db):
    web_id = create_application(_app_data(company="WebCo", jd_url="https://example.com/job"))
    script_id = create_application(_app_data(company="ScriptCo", jd_url="javascript:alert(1)"))
    web_page = client.get(f"/applications/{web_id}").text
    assert 'href="https://example.com/job"' in web_page
    script_page = client.get(f"/applications/{script_id}").text
    assert 'href="javascript:' not in script_page
    assert "javascript:alert(1)" in script_page
    listing = client.get("/applications").text
    assert 'href="https://example.com/job"' in listing
    assert 'href="javascript:' not in listing
    assert f'href="/applications/{script_id}"' in listing


def test_non_http_job_link_is_accepted_by_the_form(client):
    response = client.post("/applications/new", data={**_form(), "jd_url": "ftp://example.com/job", "source": "other"})
    assert response.status_code == 303
    assert list_applications()[0]["jd_url"] == "ftp://example.com/job"
