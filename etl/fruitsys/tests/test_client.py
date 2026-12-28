"""Tests for FruitSysClient: login-guard, max-2 re-login cap, jitter, backoff, and read-only form POSTs."""

from __future__ import annotations

import io
import json

import httpx
import pytest

from fruitsys_etl.alerts import AlertDispatcher
from fruitsys_etl.client import FruitSysClient, is_login_html
from fruitsys_etl.exceptions import AuthRetryExhaustedError, FruitSysError
from tests.fixtures import AUTHENTICATED_INDEX_HTML, LOGIN_HTML_2476


def test_login_html_fixture_is_2476_bytes_and_detected() -> None:
    assert len(LOGIN_HTML_2476.encode("utf-8")) == 2476
    assert is_login_html(LOGIN_HTML_2476, "text/html; charset=utf-8", expect_json=True)
    assert is_login_html(LOGIN_HTML_2476, "text/html; charset=utf-8", expect_json=False)
    assert is_login_html("<html><body>oops</body></html>", "text/html", expect_json=True)
    assert not is_login_html('[{"id": 1}]', "application/json", expect_json=True)
    # Live PHP quirk: JSON payload served with Content-Type: text/html; charset=UTF-8!
    assert not is_login_html(
        '{"munkanapok": [{"munkanapid": "100002312"}]}',
        "text/html; charset=UTF-8",
        expect_json=True,
    )
    assert not is_login_html(
        '  [{"id": 1}]',
        "text/html; charset=UTF-8",
        expect_json=True,
    )


def test_php_json_served_as_text_html_succeeds_without_relogin() -> None:
    """Regression test for Bug 1: POST /raktar/munkanapvalasztas_munkanapfeltolt.php returns
    HTTP 200 with Content-Type: text/html; charset=UTF-8 and valid JSON body.
    """
    payload_text = json.dumps(
        {
            "munkanapok": [
                {
                    "nyitas_ido": "2026-12-27 11:35:09",
                    "nyitzar": "2026-12-27 11:35:09 - 2026-12-27 20:13:04",
                    "munkanapid": "100002312",
                    "nap": "27",
                }
            ]
        }
    )

    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/raktar/index.php" and request.method == "POST":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if request.url.path == "/raktar/munkanapvalasztas_munkanapfeltolt.php":
            return httpx.Response(
                200,
                text=payload_text,
                headers={"Content-Type": "text/html; charset=UTF-8"},
            )
        return httpx.Response(404)

    client = FruitSysClient(
        base_url="https://cloud.fruitsys.hu",
        username="readonly",
        password="secret",
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
        transport=httpx.MockTransport(handler),
        sleep_fn=lambda _: None,
    )
    with client:
        res = client.post_form_json(
            "/raktar/munkanapvalasztas_munkanapfeltolt.php",
            data={"etteid": 1, "irany": 0, "ev": 2026, "honap": 12},
        )

    assert res["munkanapok"][0]["munkanapid"] == "100002312"
    assert client.relogin_count == 0


def test_http_200_loginform_triggers_auto_relogin_and_retry_success() -> None:
    calls: list[tuple[str, str]] = []
    session_expired_once = {"triggered": False}

    def handler(request: httpx.Request) -> httpx.Response:
        calls.append((request.method, request.url.path))
        if request.url.path == "/raktar/index.php" and request.method == "POST":
            body = request.content.decode("utf-8")
            assert "user_name=readonly" in body
            assert "user_password=secret" in body
            assert "user_rememberme=1" in body
            return httpx.Response(
                200,
                text=AUTHENTICATED_INDEX_HTML,
                headers={"Set-Cookie": "PHPSESSID=fresh_sess; Path=/"},
            )
        if request.url.path == "/raktar/raktarak.php":
            if not session_expired_once["triggered"]:
                session_expired_once["triggered"] = True
                return httpx.Response(
                    200,
                    text=LOGIN_HTML_2476,
                    headers={"Content-Type": "text/html; charset=utf-8"},
                )
            return httpx.Response(200, json=[{"raktarid": 2, "nev": "Bistro"}])
        return httpx.Response(404)

    sleeps: list[float] = []
    client = FruitSysClient(
        base_url="https://cloud.fruitsys.hu",
        username="readonly",
        password="secret",
        transport=httpx.MockTransport(handler),
        sleep_fn=sleeps.append,
        rand_fn=lambda a, b: 300.0,
    )
    with client:
        data = client.get_json("/raktar/raktarak.php")

    assert data == [{"raktarid": 2, "nev": "Bistro"}]
    assert client.relogin_count == 1
    assert calls == [
        ("POST", "/raktar/index.php"),
        ("GET", "/raktar/raktarak.php"),
        ("POST", "/raktar/index.php"),
        ("GET", "/raktar/raktarak.php"),
    ]
    assert len(sleeps) == 3
    assert all(s == pytest.approx(0.3) for s in sleeps)


def test_post_form_json_also_protected_by_login_guard() -> None:
    expired = {"once": False}

    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/raktar/index.php" and request.method == "POST":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if request.url.path == "/raktar/munkanapvalasztas_munkanapfeltolt.php":
            assert request.method == "POST"
            if not expired["once"]:
                expired["once"] = True
                return httpx.Response(200, text=LOGIN_HTML_2476, headers={"Content-Type": "text/html"})
            return httpx.Response(200, json={"ev": "2026", "honap": "11", "munkanapok": []})
        return httpx.Response(404)

    client = FruitSysClient(
        base_url="https://cloud.fruitsys.hu",
        username="readonly",
        password="secret",
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
        transport=httpx.MockTransport(handler),
        sleep_fn=lambda _: None,
    )
    with client:
        res = client.post_form_json(
            "/raktar/munkanapvalasztas_munkanapfeltolt.php",
            data={"etteid": 1, "irany": 1, "ev": 2026, "honap": 12},
        )
    assert res == {"ev": "2026", "honap": "11", "munkanapok": []}
    assert client.relogin_count == 1


def test_max_2_relogin_cap_raises_and_emits_p0_alert() -> None:
    login_posts = 0
    endpoint_gets = 0

    def handler(request: httpx.Request) -> httpx.Response:
        nonlocal login_posts, endpoint_gets
        if request.url.path == "/raktar/index.php" and request.method == "POST":
            login_posts += 1
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if request.url.path == "/raktar/alapanyag_query.php":
            endpoint_gets += 1
            return httpx.Response(
                200,
                text=LOGIN_HTML_2476,
                headers={"Content-Type": "text/html"},
            )
        return httpx.Response(404)

    stream = io.StringIO()
    alerts = AlertDispatcher(stream=stream)
    client = FruitSysClient(
        base_url="https://cloud.fruitsys.hu",
        username="readonly",
        password="secret",
        max_relogin_attempts=2,
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
        transport=httpx.MockTransport(handler),
        sleep_fn=lambda _: None,
        alerts=alerts,
    )

    with client, pytest.raises(AuthRetryExhaustedError):
        client.get_json("/raktar/alapanyag_query.php")

    assert login_posts == 3
    assert client.relogin_count == 2
    assert endpoint_gets == 3

    assert len(alerts.emitted) == 1
    ev = alerts.emitted[0]
    assert ev.severity == "P0"
    assert ev.event_type == "auth_failure"
    parsed_stdout = json.loads(stream.getvalue().strip())
    assert parsed_stdout["severity"] == "P0"
    assert parsed_stdout["event_type"] == "auth_failure"


def test_exponential_backoff_on_5xx_and_transport_errors() -> None:
    attempts = {"count": 0}

    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/raktar/index.php":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        attempts["count"] += 1
        if attempts["count"] == 1:
            raise httpx.ConnectTimeout("timeout")
        if attempts["count"] == 2:
            return httpx.Response(503, text="Service Unavailable")
        if attempts["count"] == 3:
            return httpx.Response(502, text="Bad Gateway")
        return httpx.Response(200, json=[{"ok": True}])

    sleeps: list[float] = []
    client = FruitSysClient(
        base_url="https://cloud.fruitsys.hu",
        username="readonly",
        password="secret",
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
        backoff_schedule=(2.0, 6.0, 15.0),
        transport=httpx.MockTransport(handler),
        sleep_fn=sleeps.append,
    )
    with client:
        result = client.get_json("/raktar/afa_query.php")

    assert result == [{"ok": True}]
    assert sleeps == [2.0, 6.0, 15.0]


def test_backoff_exhausted_raises_fruitsys_error() -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/raktar/index.php":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        return httpx.Response(500, text="Internal Server Error")

    sleeps: list[float] = []
    client = FruitSysClient(
        base_url="https://cloud.fruitsys.hu",
        username="readonly",
        password="secret",
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
        backoff_schedule=(2.0, 6.0, 15.0),
        transport=httpx.MockTransport(handler),
        sleep_fn=sleeps.append,
    )
    with client, pytest.raises(FruitSysError, match="HTTP 500"):
        client.get_json("/raktar/afa_query.php")
    assert sleeps == [2.0, 6.0, 15.0]


@pytest.mark.parametrize(
    "blocked_url",
    [
        "fogyas3.php",
        "/raktar/fogyas3.php",
        "/raktar/FOGYAS3.PHP?ette=1",
        "https://cloud.fruitsys.hu/raktar/FOGYAS3.PHP?ette=1",
        "/raktar/fogyas.php",
        "/raktar/fogyas_megtekint.php",
        "/raktar/sub/../fogyas3.php",
        "/raktar/%66ogyas3.php",
        "/raktar/%2566ogyas3.php",
        "/raktar/stat_fogyas.php",
        "/raktar/zaras_ment.php",
        "/raktar/zaras_mentes.php",
        "/raktar/termek_mentes.php",
        "/raktar/tetel_torol.php",
        "/raktar/item_delete.php",
        "/raktar/order_save.php",
        "/raktar/doc_insert.php",
        "/raktar/price_update.php",
        "/raktar/user_create.php",
        "/raktar/dblevet.php",
        "/raktar/dblevet_run.php",
        "/raktar/edituser.php",
        "/raktar/edituser_pw.php",
        "/raktar/szamlaimport_nav.php",
        "/raktar/bevetelezes.php",
        "/raktar/atvetelezes.php",
        "/raktar/kivetelezes.php",
        "/raktar/selejtezes.php",
        "/raktar/felfozes.php",
        "/raktar/leltar.php",
        "/raktar/reszstand.php",
    ],
)
def test_p0_hard_blacklist_blocks_get_post_and_raw_httpx_with_zero_wire_traffic(
    blocked_url: str,
) -> None:
    """P0 guardrail: blacklisted endpoints raise ForbiddenEndpointError with ZERO bytes sent over transport."""
    from fruitsys_etl import ForbiddenEndpointError as ExportedForbiddenEndpointError
    from fruitsys_etl.endpoints import EndpointRegistry, assert_safe_fruitsys_path
    from fruitsys_etl.exceptions import ForbiddenEndpointError

    assert ExportedForbiddenEndpointError is ForbiddenEndpointError

    wire_calls: list[tuple[str, str]] = []

    def handler(request: httpx.Request) -> httpx.Response:
        wire_calls.append((request.method, str(request.url)))
        return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)

    for method in ("GET", "POST", "HEAD", "DELETE"):
        with pytest.raises(ForbiddenEndpointError):
            assert_safe_fruitsys_path(method, blocked_url)

    client = FruitSysClient(
        base_url="https://cloud.fruitsys.hu",
        username="readonly",
        password="secret",
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
        transport=httpx.MockTransport(handler),
        sleep_fn=lambda _: None,
    )
    with client:
        with pytest.raises(ForbiddenEndpointError):
            client.get_json(blocked_url)
        with pytest.raises(ForbiddenEndpointError):
            client.get_html(blocked_url)
        with pytest.raises(ForbiddenEndpointError):
            client.post_form_json(blocked_url, data={"ette": "1"})
        with pytest.raises(ForbiddenEndpointError):
            client.post_form_html(blocked_url, data={"ette": "1"})
        with pytest.raises(ForbiddenEndpointError):
            client.head(blocked_url)
        # Defense-in-depth httpx event_hooks guard even on raw client._client calls!
        with pytest.raises(ForbiddenEndpointError):
            client._client.get(blocked_url)
        with pytest.raises(ForbiddenEndpointError):
            client._client.post(blocked_url, data={"x": "1"})

    assert wire_calls == []

    # EndpointRegistry overrides must also reject blacklisted paths
    reg = EndpointRegistry()
    with pytest.raises(ForbiddenEndpointError):
        reg.apply_overrides(overrides_dict={"stock_movements_usage": {"path": blocked_url}})


@pytest.mark.parametrize(
    ("method", "allowed_path"),
    [
        ("POST", "/raktar/index.php"),
        ("POST", "/raktar/keszlet.php"),
        ("POST", "/raktar/munkanapvalasztas_munkanapfeltolt.php"),
        ("POST", "/raktar/modosito_master.php"),
        ("GET", "/raktar/tranzakcio_lista.php"),
        ("GET", "/raktar/tranzakcio_tetel.php"),
        ("GET", "/raktar/szamlalista20.php"),
        ("GET", "/raktar/szamlalista20_master.php"),
        ("GET", "/raktar/szamlalista_master.php"),
        ("GET", "/raktar/afa_query.php"),
        ("GET", "/raktar/alapanyag_query.php"),
        ("GET", "/raktar/termek_query.php"),
        ("GET", "/raktar/recepturatetelek_query.php"),
        ("GET", "/raktar/amozgas_master.php"),
        ("GET", "/raktar/raktarak.php"),
        ("GET", "/raktar/alapanyagcsoportok.php"),
        ("GET", "/raktar/szallitok.php"),
        ("GET", "/raktar/beszerzesiarlista.php"),
        ("POST", "/raktar/zaras/osszevont.php"),
        ("POST", "/raktar/zaras/ertekesites_csatornankent.php"),
        ("POST", "/raktar/zaras/penznemenkenti.php"),
    ],
)
def test_p0_blacklist_allows_all_verified_readonly_endpoints(method: str, allowed_path: str) -> None:
    from fruitsys_etl.endpoints import assert_safe_fruitsys_path

    assert_safe_fruitsys_path(method, allowed_path)
