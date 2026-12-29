"""Pure Python headless FruitSys HTTP client with login-guard, jitter, and backoff."""

from __future__ import annotations

import logging
import random
import re
import threading
import time
from collections.abc import Callable
from typing import TYPE_CHECKING, Any

import httpx

from fruitsys_etl.endpoints import assert_safe_fruitsys_path
from fruitsys_etl.exceptions import (
    AuthRetryExhaustedError,
    FruitSysError,
    LoginRequiredError,
    ParseError,
)

if TYPE_CHECKING:
    from fruitsys_etl.alerts import AlertDispatcher

logger = logging.getLogger(__name__)

_LOGIN_FORM_RE = re.compile(r"""name\s*=\s*["']loginform["']""", re.IGNORECASE)
_LOGIN_TITLE_RE = re.compile(r"<title>\s*php-login-advanced\s*</title>", re.IGNORECASE)
_HTML_PREFIX_RE = re.compile(r"^\s*(?:<!doctype\s+html|<html\b|<head\b|<form\b)", re.IGNORECASE)

LOGIN_PATH = "/raktar/index.php"


def is_login_html(
    body: str,
    content_type: str | None = None,
    *,
    expect_json: bool = True,
) -> bool:
    """Detect panique/php-login-advanced HTTP 200 login HTML or unexpected HTML on JSON endpoints.

    Live FruitSys PHP endpoints (e.g. `munkanapvalasztas_munkanapfeltolt.php`) sometimes serve
    valid JSON (`{"munkanapok": [...]}`) with `Content-Type: text/html; charset=UTF-8`.
    Therefore, when `expect_json=True`, a `text/html` response is treated as login HTML ONLY if
    it contains login markers OR does NOT start with `{` / `[`.
    """
    if not body:
        return False
    if _LOGIN_FORM_RE.search(body) or _LOGIN_TITLE_RE.search(body):
        return True
    if expect_json:
        if body.lstrip().startswith(("{", "[")):
            return False
        ct = (content_type or "").lower()
        if "text/html" in ct:
            return True
        if _HTML_PREFIX_RE.match(body):
            return True
    return False


class FruitSysClient:
    """Lightweight read-only HTTP client for cloud.fruitsys.hu.

    Features:
    - Pure Python httpx.Client + CookieJar (zero browser/Playwright overhead).
    - Concurrency-1 serialized requests with 250-500 ms jitter.
    - Exponential backoff (2s -> 6s -> 15s, max 3 retries) on transport errors / 5xx / 429.
    - panique/php-login-advanced form login & HTTP 200 login-HTML guard.
    - Hard cap of max 2 re-login attempts per run (raises AuthRetryExhaustedError + P0 alert).
    """

    def __init__(
        self,
        *,
        base_url: str,
        username: str,
        password: str,
        remember_me: bool = True,
        timeout: float = 30.0,
        rate_limit_min_ms: int = 250,
        rate_limit_max_ms: int = 500,
        max_relogin_attempts: int = 2,
        backoff_schedule: tuple[float, ...] = (2.0, 6.0, 15.0),
        transport: httpx.BaseTransport | None = None,
        sleep_fn: Callable[[float], None] = time.sleep,
        rand_fn: Callable[[float, float], float] = random.uniform,
        alerts: AlertDispatcher | None = None,
    ) -> None:
        self.base_url = base_url.rstrip("/")
        self.username = username
        self.password = password
        self.remember_me = remember_me
        self.timeout = timeout
        self.rate_limit_min_ms = max(0, rate_limit_min_ms)
        self.rate_limit_max_ms = max(self.rate_limit_min_ms, rate_limit_max_ms)
        self.max_relogin_attempts = max_relogin_attempts
        self.backoff_schedule = backoff_schedule
        self._sleep = sleep_fn
        self._rand = rand_fn
        self._alerts = alerts

        self._lock = threading.Lock()
        self._cookies = httpx.Cookies()
        self._client = httpx.Client(
            base_url=self.base_url,
            cookies=self._cookies,
            timeout=self.timeout,
            follow_redirects=True,
            headers={
                "User-Agent": "order-app-fruitsys-etl/0.2 (pure-python-httpx)",
                "Accept-Language": "hu-HU,hu;q=0.9,en;q=0.8",
            },
            event_hooks={"request": [self._guard_httpx_request]},
            transport=transport,
        )
        self._logged_in = False
        self._relogin_count = 0
        self._request_count = 0

    @staticmethod
    def _guard_httpx_request(request: httpx.Request) -> None:
        """Defense-in-depth httpx request hook: blocks forbidden paths even on raw self._client calls."""
        assert_safe_fruitsys_path(request.method, str(request.url))

    @property
    def relogin_count(self) -> int:
        return self._relogin_count

    @property
    def request_count(self) -> int:
        return self._request_count

    @property
    def cookies(self) -> httpx.Cookies:
        return self._client.cookies

    def close(self) -> None:
        self._client.close()

    def __enter__(self) -> FruitSysClient:
        return self

    def __exit__(self, *args: object) -> None:
        self.close()

    def _apply_jitter(self) -> None:
        if self._request_count > 0 and self.rate_limit_max_ms > 0:
            delay_ms = self._rand(self.rate_limit_min_ms, self.rate_limit_max_ms)
            if delay_ms > 0:
                self._sleep(delay_ms / 1000.0)

    def _send_with_backoff(
        self,
        method: str,
        path: str,
        *,
        params: dict[str, Any] | None = None,
        data: dict[str, Any] | None = None,
        headers: dict[str, str] | None = None,
    ) -> httpx.Response:
        assert_safe_fruitsys_path(method, path)
        max_attempts = len(self.backoff_schedule) + 1
        last_exc: Exception | None = None

        for attempt in range(max_attempts):
            self._apply_jitter()
            self._request_count += 1
            try:
                response = self._client.request(
                    method=method,
                    url=path,
                    params=params,
                    data=data,
                    headers=headers,
                )
            except (httpx.TransportError, httpx.TimeoutException) as exc:
                last_exc = exc
                if attempt < len(self.backoff_schedule):
                    wait_s = self.backoff_schedule[attempt]
                    logger.warning(
                        "FruitSys %s %s transport error (%s); retrying in %.1fs (%d/%d)",
                        method,
                        path,
                        exc,
                        wait_s,
                        attempt + 1,
                        len(self.backoff_schedule),
                    )
                    self._sleep(wait_s)
                    continue
                raise FruitSysError(f"Transport error calling {method} {path}: {exc}") from exc

            if response.status_code >= 500 or response.status_code == 429:
                if attempt < len(self.backoff_schedule):
                    wait_s = self.backoff_schedule[attempt]
                    logger.warning(
                        "FruitSys %s %s returned HTTP %d; retrying in %.1fs (%d/%d)",
                        method,
                        path,
                        response.status_code,
                        wait_s,
                        attempt + 1,
                        len(self.backoff_schedule),
                    )
                    self._sleep(wait_s)
                    continue
                raise FruitSysError(
                    f"FruitSys {method} {path} failed with HTTP {response.status_code} after retries"
                )

            if response.status_code >= 400:
                raise FruitSysError(
                    f"FruitSys {method} {path} returned HTTP {response.status_code}"
                )

            return response

        raise FruitSysError(f"FruitSys {method} {path} failed: {last_exc}")

    def login(self) -> None:
        """Authenticate via panique/php-login-advanced POST /raktar/index.php."""
        with self._lock:
            self._login_unlocked()

    def _login_unlocked(self) -> None:
        if not self.username or not self.password:
            raise LoginRequiredError("FRUITSYS_USERNAME and FRUITSYS_PASSWORD must be configured")

        form: dict[str, str] = {
            "user_name": self.username,
            "user_password": self.password,
            "login": "Bejelentkezés",
        }
        if self.remember_me:
            form["user_rememberme"] = "1"

        response = self._send_with_backoff(
            "POST",
            LOGIN_PATH,
            data=form,
            headers={"Content-Type": "application/x-www-form-urlencoded"},
        )
        if is_login_html(response.text, response.headers.get("content-type"), expect_json=False):
            self._logged_in = False
            raise LoginRequiredError(
                "FruitSys login returned login form HTML (invalid credentials or locked account)"
            )
        self._logged_in = True

    def _ensure_logged_in_unlocked(self) -> None:
        if not self._logged_in:
            self._login_unlocked()

    def _trigger_auth_exhausted(self, path: str, reason: str) -> AuthRetryExhaustedError:
        message = (
            f"FruitSys re-login cap ({self.max_relogin_attempts}) exhausted while requesting "
            f"{path}: {reason}"
        )
        if self._alerts is not None:
            self._alerts.emit_auth_failure(
                message=message,
                endpoint=path,
                relogin_attempts=self._relogin_count,
                max_relogin_attempts=self.max_relogin_attempts,
            )
        return AuthRetryExhaustedError(message)

    def _request_guarded(
        self,
        method: str,
        path: str,
        *,
        params: dict[str, Any] | None = None,
        data: dict[str, Any] | None = None,
        expect_json: bool = True,
    ) -> httpx.Response:
        # P0 guardrail BEFORE any login, jitter, or HTTP traffic
        assert_safe_fruitsys_path(method, path)
        with self._lock:
            if not self._logged_in:
                try:
                    self._login_unlocked()
                except LoginRequiredError as exc:
                    while self._relogin_count < self.max_relogin_attempts:
                        self._relogin_count += 1
                        try:
                            self._login_unlocked()
                            break
                        except LoginRequiredError:
                            continue
                    if not self._logged_in:
                        raise self._trigger_auth_exhausted(path, str(exc)) from exc

            while True:
                headers: dict[str, str] | None = None
                if expect_json:
                    headers = {"Accept": "application/json, text/javascript, */*; q=0.01"}
                if method == "POST":
                    headers = dict(headers or {})
                    headers["Content-Type"] = "application/x-www-form-urlencoded"
                response = self._send_with_backoff(
                    method,
                    path,
                    params=params,
                    data=data,
                    headers=headers,
                )
                if not is_login_html(
                    response.text,
                    response.headers.get("content-type"),
                    expect_json=expect_json,
                ):
                    return response

                logger.warning(
                    "FruitSys login-guard triggered on %s %s (relogin_count=%d/%d)",
                    method,
                    path,
                    self._relogin_count,
                    self.max_relogin_attempts,
                )
                self._logged_in = False

                if self._relogin_count >= self.max_relogin_attempts:
                    raise self._trigger_auth_exhausted(
                        path,
                        "Received HTTP 200 login HTML after max re-login attempts",
                    )

                self._relogin_count += 1
                try:
                    self._login_unlocked()
                except LoginRequiredError as exc:
                    if self._relogin_count >= self.max_relogin_attempts:
                        raise self._trigger_auth_exhausted(path, str(exc)) from exc

    def get_json(self, path: str, params: dict[str, Any] | None = None) -> Any:
        """Perform a read-only GET expecting a JSON payload, with login-guard protection."""
        response = self._request_guarded("GET", path, params=params, expect_json=True)
        try:
            return response.json()
        except ValueError as exc:
            raise ParseError(f"Invalid JSON returned from {path}: {exc}") from exc

    def get_html(self, path: str, params: dict[str, Any] | None = None) -> str:
        """Perform a read-only GET expecting HTML (e.g., keszlet.php or discovery crawl)."""
        response = self._request_guarded("GET", path, params=params, expect_json=False)
        return response.text

    def post_form_json(self, path: str, data: dict[str, Any] | None = None) -> Any:
        """Perform a read-only AJAX query POST (e.g. munkanapvalasztas_munkanapfeltolt.php)."""
        response = self._request_guarded("POST", path, data=data, expect_json=True)
        try:
            return response.json()
        except ValueError as exc:
            raise ParseError(f"Invalid JSON returned from POST {path}: {exc}") from exc

    def post_form_html(self, path: str, data: dict[str, Any] | None = None) -> str:
        """Perform a read-only query form POST (e.g. keszlet.php historical date/warehouse query)."""
        response = self._request_guarded("POST", path, data=data, expect_json=False)
        return response.text

    def head(self, path: str, params: dict[str, Any] | None = None) -> httpx.Response:
        """Perform a read-only HEAD request (used by read-only discovery probes)."""
        assert_safe_fruitsys_path("HEAD", path)
        with self._lock:
            self._ensure_logged_in_unlocked()
            return self._send_with_backoff("HEAD", path, params=params)
