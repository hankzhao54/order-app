"""One-shot read-only FruitSys endpoint discovery probe (GET/HEAD only, zero writes)."""

from __future__ import annotations

import json
import re
import unicodedata
from dataclasses import asdict, dataclass, field
from html.parser import HTMLParser
from typing import Any
from urllib.parse import urljoin, urlparse

from fruitsys_etl.client import FruitSysClient
from fruitsys_etl.endpoints import assert_safe_fruitsys_path, is_safe_fruitsys_path

TARGET_MENU_LABELS: dict[str, tuple[str, ...]] = {
    "workdays": ("munkanapok", "munkanap"),
    "receipts": ("szamla lista", "szamlalista", "szamlalista20", "nyugtak", "bizonylatok"),
    "daily_closing_payments": (
        "napi zarasok",
        "penznemenkenti forgalom",
        "fizetesi modok",
        "fizetesbontas",
        "lekerdezes",
    ),
    "product_modifier_sales": ("termek forgalom", "termek_forgalom", "modosito forgalom", "modosito_forgalom"),
    "channel_delivery_sales": (
        "ertekesites csatornankent",
        "ertekesites_csatornankent",
        "csatorna",
        "foodora",
        "netpincer",
        "wolt",
    ),
    "stock_movements_usage": ("alapanyag mozgas", "amozgas", "keszlet mozgas"),
}

_KENDO_READ_URL_RE = re.compile(
    r"""read\s*:\s*(?:\{[^}]*?url\s*:\s*)?["']([^"'?#]+\.php(?:\?[^"']*)?)["']""",
    re.IGNORECASE | re.DOTALL,
)
_AJAX_URL_RE = re.compile(
    r"""\burl\s*:\s*["']([^"'?#]+\.php(?:\?[^"']*)?)["']""",
    re.IGNORECASE,
)
_DATEPICKER_RE = re.compile(
    r"""\$\(\s*["']#([a-zA-Z0-9_-]+)["']\s*\)\s*\.kendoDate(?:Time)?Picker""",
    re.IGNORECASE,
)


def _fold_hu(text: str) -> str:
    normalized = unicodedata.normalize("NFKD", text)
    ascii_only = "".join(ch for ch in normalized if not unicodedata.combining(ch))
    return re.sub(r"\s+", " ", ascii_only).strip().lower()


class _LinkAndFormParser(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.links: list[tuple[str, str]] = []
        self.forms: list[dict[str, Any]] = []
        self._current_href: str | None = None
        self._current_link_text: list[str] = []
        self._current_form: dict[str, Any] | None = None

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        attr_map = {k.lower(): (v or "") for k, v in attrs}
        t = tag.lower()
        if t == "a" and "href" in attr_map:
            self._current_href = attr_map["href"].strip()
            self._current_link_text = []
        elif t == "form":
            self._current_form = {
                "action": attr_map.get("action", ""),
                "method": (attr_map.get("method") or "GET").upper(),
                "inputs": [],
            }
        elif t in {"input", "select"} and self._current_form is not None:
            self._current_form["inputs"].append(
                {
                    "tag": t,
                    "name": attr_map.get("name", ""),
                    "id": attr_map.get("id", ""),
                    "type": attr_map.get("type", ""),
                    "value": attr_map.get("value", ""),
                }
            )

    def handle_data(self, data: str) -> None:
        if self._current_href is not None:
            self._current_link_text.append(data)

    def handle_endtag(self, tag: str) -> None:
        t = tag.lower()
        if t == "a" and self._current_href is not None:
            label = re.sub(r"\s+", " ", "".join(self._current_link_text)).strip()
            self.links.append((self._current_href, label))
            self._current_href = None
            self._current_link_text = []
        elif t == "form" and self._current_form is not None:
            self.forms.append(self._current_form)
            self._current_form = None


@dataclass(slots=True)
class DiscoveredPage:
    category: str
    menu_label: str
    page_path: str
    kendo_read_urls: list[str] = field(default_factory=list)
    ajax_urls: list[str] = field(default_factory=list)
    date_filter_inputs: list[dict[str, Any]] = field(default_factory=list)
    datepickers: list[str] = field(default_factory=list)


@dataclass(slots=True)
class DiscoveryReport:
    base_url: str
    discovered_pages: list[DiscoveredPage] = field(default_factory=list)
    keszlet_forms: list[dict[str, Any]] = field(default_factory=list)
    keszlet_datepickers: list[str] = field(default_factory=list)
    suggested_overrides: dict[str, dict[str, str]] = field(default_factory=dict)

    def to_json(self) -> str:
        return json.dumps(asdict(self), ensure_ascii=False, indent=2)

    def to_markdown(self) -> str:
        lines = [
            "# FruitSys Read-Only Endpoint Discovery Report",
            "",
            f"- Base URL: `{self.base_url}`",
            f"- Discovered pages: **{len(self.discovered_pages)}**",
            "",
            "## Discovered Pending Endpoints",
            "",
            "| Category | Menu Label | Page | Kendo Read URLs |",
            "|---|---|---|---|",
        ]
        for page in self.discovered_pages:
            urls = ", ".join(f"`{u}`" for u in page.kendo_read_urls) or "_none found_"
            lines.append(
                f"| `{page.category}` | {page.menu_label} | `{page.page_path}` | {urls} |"
            )

        lines.extend(["", "## `keszlet.php` Date Filter Inspection", ""])
        if self.keszlet_forms:
            for form in self.keszlet_forms:
                inputs = ", ".join(
                    f"`{inp['name'] or inp['id']}` ({inp['type'] or inp['tag']})"
                    for inp in form.get("inputs", [])
                    if inp.get("name") or inp.get("id")
                )
                lines.append(
                    f"- Form `{form['method']}` action=`{form['action'] or '(self)'}`: {inputs or '(no named inputs)'}"
                )
        else:
            lines.append("- No `<form>` elements detected on `keszlet.php`.")
        if self.keszlet_datepickers:
            dp = ", ".join(f"`#{x}`" for x in self.keszlet_datepickers)
            lines.append(f"- Kendo DatePickers detected: {dp}")

        lines.extend(
            [
                "",
                "## Suggested `FRUITSYS_ENDPOINTS_OVERRIDE_JSON`",
                "",
                "```json",
                json.dumps(self.suggested_overrides, ensure_ascii=False, indent=2),
                "```",
            ]
        )
        return "\n".join(lines)


def _normalize_raktar_path(href: str, base_path: str = "/raktar/index.php") -> str | None:
    if not href or href.startswith(("#", "javascript:", "mailto:")):
        return None
    joined = urljoin(f"https://example.invalid{base_path}", href)
    parsed = urlparse(joined)
    if parsed.netloc and parsed.netloc != "example.invalid":
        return None
    return parsed.path


def _extract_script_urls(html: str, current_page: str) -> tuple[list[str], list[str], list[str]]:
    kendo_urls: list[str] = []
    ajax_urls: list[str] = []
    seen_kendo: set[str] = set()
    seen_ajax: set[str] = set()

    for m in _KENDO_READ_URL_RE.finditer(html):
        norm = _normalize_raktar_path(m.group(1), current_page)
        if norm and norm not in seen_kendo and is_safe_fruitsys_path("GET", norm):
            seen_kendo.add(norm)
            kendo_urls.append(norm)

    for m in _AJAX_URL_RE.finditer(html):
        norm = _normalize_raktar_path(m.group(1), current_page)
        if norm and norm not in seen_ajax and is_safe_fruitsys_path("GET", norm):
            seen_ajax.add(norm)
            ajax_urls.append(norm)

    datepickers = sorted(set(_DATEPICKER_RE.findall(html)))
    return kendo_urls, ajax_urls, datepickers


def _match_category(label: str, path: str) -> str | None:
    haystack = f"{_fold_hu(label)} {_fold_hu(path)}"
    for category, keywords in TARGET_MENU_LABELS.items():
        if any(kw in haystack for kw in keywords):
            return category
    return None


def discover_endpoints(
    client: FruitSysClient,
    *,
    entry_path: str = "/raktar/index.php",
    keszlet_path: str = "/raktar/keszlet.php",
) -> DiscoveryReport:
    """Crawl FruitSys navigation and target report pages using strictly read-only GET requests."""
    # Explicit blacklisted entry/target paths raise ForbiddenEndpointError immediately
    assert_safe_fruitsys_path("GET", entry_path)
    assert_safe_fruitsys_path("GET", keszlet_path)

    report = DiscoveryReport(base_url=client.base_url)

    index_html = client.get_html(entry_path)
    parser = _LinkAndFormParser()
    parser.feed(index_html)

    visited_paths: set[str] = set()
    for href, label in parser.links:
        page_path = _normalize_raktar_path(href, entry_path)
        if not page_path or page_path in visited_paths:
            continue
        if not is_safe_fruitsys_path("GET", page_path):
            continue
        category = _match_category(label, page_path)
        if category is None:
            continue
        visited_paths.add(page_path)

        page_html = client.get_html(page_path)
        page_parser = _LinkAndFormParser()
        page_parser.feed(page_html)
        kendo_urls, ajax_urls, datepickers = _extract_script_urls(page_html, page_path)

        date_inputs: list[dict[str, Any]] = []
        for form in page_parser.forms:
            for inp in form.get("inputs", []):
                hint = _fold_hu(f"{inp.get('name', '')} {inp.get('id', '')} {inp.get('type', '')}")
                if any(tok in hint for tok in ("date", "datum", "tol", "ig", "nap", "idopont", "ido")):
                    date_inputs.append(inp)

        report.discovered_pages.append(
            DiscoveredPage(
                category=category,
                menu_label=label or page_path,
                page_path=page_path,
                kendo_read_urls=kendo_urls,
                ajax_urls=ajax_urls,
                date_filter_inputs=date_inputs,
                datepickers=datepickers,
            )
        )
        if category not in report.suggested_overrides:
            candidate = kendo_urls[0] if kendo_urls else (ajax_urls[0] if ajax_urls else None)
            if candidate:
                report.suggested_overrides[category] = {"path": candidate}

    # Inspect keszlet.php date filter forms (strictly GET)
    keszlet_html = client.get_html(keszlet_path)
    kz_parser = _LinkAndFormParser()
    kz_parser.feed(keszlet_html)
    _, _, kz_datepickers = _extract_script_urls(keszlet_html, keszlet_path)
    report.keszlet_forms = kz_parser.forms
    report.keszlet_datepickers = kz_datepickers

    return report
