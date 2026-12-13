"""Host header and Sec-Fetch-Site checks for a localhost-only app."""

import pytest

from app.queries import list_applications


FORM = {"company": "GuardCo", "role_title": "Engineer", "status": "applied", "source": "other", "work_mode": "remote"}


@pytest.mark.parametrize("host", ["localhost:9000", "127.0.0.1:9101", "[::1]:9000", "localhost", "LOCALHOST:9000"])
def test_local_hosts_are_served(client, host):
    assert client.get("/health", headers={"host": host}).status_code == 200


@pytest.mark.parametrize("host", ["evil.example", "evil.example:9000", "127.0.0.1.nip.io", ""])
def test_other_hosts_are_refused(client, host):
    response = client.get("/export.csv", headers={"host": host})
    assert response.status_code == 400
    assert "job_applications" not in response.headers.get("content-disposition", "")


def test_default_allowed_hosts_exclude_testserver(monkeypatch):
    from app.config import allowed_hosts
    monkeypatch.delenv("ALLOWED_HOSTS", raising=False)
    assert allowed_hosts() == {"localhost", "127.0.0.1", "::1"}


@pytest.mark.parametrize("fetch_site", ["cross-site", "same-site"])
def test_cross_site_posts_are_refused(client, fetch_site):
    response = client.post("/applications/new", data=FORM, headers={"sec-fetch-site": fetch_site})
    assert response.status_code == 403
    assert list_applications(search="GuardCo") == []
    restore = client.post("/backup/restore", data={"confirm": "1"}, files={"file": ("b.zip", b"x", "application/zip")},
                          headers={"sec-fetch-site": fetch_site})
    assert restore.status_code == 403


@pytest.mark.parametrize("headers", [{}, {"sec-fetch-site": "same-origin"}, {"sec-fetch-site": "none"}])
def test_same_origin_and_scripted_posts_are_allowed(client, headers):
    assert client.post("/applications/new", data=FORM, headers=headers).status_code == 303


def test_cross_site_get_is_allowed(client):
    assert client.get("/", headers={"sec-fetch-site": "cross-site"}).status_code == 200


def test_cdn_stylesheet_carries_an_integrity_hash(client):
    page = client.get("/").text
    for tag in [t for t in page.split("<") if "cdn.jsdelivr.net" in t]:
        assert 'integrity="sha384-' in tag
        assert 'crossorigin="anonymous"' in tag
    assert "cdn.jsdelivr.net" in page


@pytest.mark.parametrize("origin", ["http://evil.example", "http://testserver:9001", "http://localhost", "null"])
def test_post_from_another_origin_without_sec_fetch_site_is_refused(client, origin):
    response = client.post("/applications/new", data=FORM, headers={"origin": origin})
    assert response.status_code == 403
    assert list_applications(search="GuardCo") == []


def test_post_from_own_origin_without_sec_fetch_site_is_allowed(client):
    assert client.post("/applications/new", data=FORM, headers={"origin": "http://testserver"}).status_code == 303
