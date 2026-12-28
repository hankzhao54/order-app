"""FruitSys endpoint catalog aligned 100% with real order-app-db + live-verified FruitSys wire protocols.

Live-verified endpoints against https://cloud.fruitsys.hu/raktar:
- Workdays: `POST /raktar/munkanapvalasztas_munkanapfeltolt.php` `{etteid, irany: 0, ev, honap}`
- Receipts: `GET /raktar/szamlalista20_master.php` `tipus=1, valtas=0, etterem, idoszak=-1,<munkanapid>, munkakezd, munkaveg, pageIndex, size=500, storno=0|1`
- Receipt payments: `GET /raktar/szamlalista_master.php` `etterem, szamlakid, tipus=2`
- Stock docs: `GET /raktar/tranzakcio_lista.php` (1-based pagination `pageIndex=1..N, size=2000`) &
  `GET /raktar/tranzakcio_tetel.php` (`masterfilter=<tranzakciolistaid>, pageIndex=1..N, size=500`)
- Recipes: `GET /raktar/recepturatetelek_query.php` (`etterem=<1..4>, pageIndex=1..N, size=5000`, positive size!)
- Stock snapshots: `POST /raktar/keszlet.php` (`storage=<wh_id>, date='YYYY-MM-DD 23:59', kiszt='0', raktarankent='1'`)
- HTML Kendo dataSource pages: `raktarak.php`, `alapanyagcsoportok.php`, `szallitok.php`, `beszerzesiarlista.php`
- Non-fatal snapshot endpoint: `kalkulacios_query.php` (returns HTTP 500 with simple GET params; logged & skipped non-fatally)
- Live-confirmed report endpoints (optional / override-activatable):
  - `termek_forgalomfr_master.php` (GET)
  - `modosito_master.php` (POST)
  - `wolt_rendelesek_master.php` (GET)
  - `netpincer_master.php` (GET)
  - `amozgas_master.php` (GET)
  - `zaras/osszevont.php` (POST)
  - `zaras/ertekesites_csatornankent.php` (POST)
"""

from __future__ import annotations

import json
import posixpath
import re
from dataclasses import dataclass, field, replace
from pathlib import Path
from typing import Any
from urllib.parse import unquote, urlsplit

from fruitsys_etl.exceptions import ForbiddenEndpointError


# ============================================================================
# P0 HARD BLACKLIST GUARDRAIL (NEVER ALLOW MUTATING / FOGYAS* ENDPOINTS)
# ============================================================================

_FORBIDDEN_BASENAME_PATTERNS: tuple[re.Pattern[str], ...] = (
    # Block ANY *fogyas*.php (fogyas3.php, fogyas.php, fogyas_megtekint.php, stat_fogyas.php, ...)
    re.compile(r".*fogyas.*\.php$", re.IGNORECASE),
    # Block FruitSys write/save/delete/trigger/mutation endpoints
    re.compile(r".*_ment.*\.php$", re.IGNORECASE),
    re.compile(r".*mentes.*\.php$", re.IGNORECASE),
    re.compile(r".*torol.*\.php$", re.IGNORECASE),
    re.compile(r".*delete.*\.php$", re.IGNORECASE),
    re.compile(r".*save.*\.php$", re.IGNORECASE),
    re.compile(r".*insert.*\.php$", re.IGNORECASE),
    re.compile(r".*update.*\.php$", re.IGNORECASE),
    re.compile(r".*create.*\.php$", re.IGNORECASE),
    re.compile(r"^dblevet.*\.php$", re.IGNORECASE),
    re.compile(r"^edituser.*\.php$", re.IGNORECASE),
    re.compile(r"^szamlaimport_nav.*\.php$", re.IGNORECASE),
)

_FORBIDDEN_EXACT_BASENAMES: frozenset[str] = frozenset(
    {
        "bevetelezes.php",
        "atvetelezes.php",
        "kivetelezes.php",
        "selejtezes.php",
        "felfozes.php",
        "leltar.php",
        "reszstand.php",
    }
)


def normalize_fruitsys_path(url_or_path: str) -> str:
    """Normalize URL/path: strip scheme/host/query, unquote up to 2 passes, normalize slashes and dot segments."""
    raw = str(url_or_path or "").strip().replace("\\", "/")
    parsed = urlsplit(raw)
    decoded = parsed.path or ""
    for _ in range(2):
        nxt = unquote(decoded)
        if nxt == decoded:
            break
        decoded = nxt
    decoded = decoded.replace("\\", "/")
    decoded = re.sub(r"/+", "/", decoded)
    if not decoded:
        return ""
    norm = posixpath.normpath(decoded)
    # posixpath.normpath preserves '//' only when there are exactly two leading slashes; collapse again
    norm = re.sub(r"/+", "/", norm)
    return norm.lower()


def assert_safe_fruitsys_path(method: str, url_or_path: str) -> None:
    """P0 defense-in-depth guardrail blocking ANY HTTP request to forbidden FruitSys endpoints.

    Raises `ForbiddenEndpointError` BEFORE any bytes are sent over the wire.
    """
    norm_path = normalize_fruitsys_path(url_or_path)
    if not norm_path:
        return

    segments = [seg for seg in norm_path.split("/") if seg]
    basename = posixpath.basename(norm_path)
    candidates = list(segments)
    if basename and basename not in candidates:
        candidates.append(basename)

    for token in candidates:
        if token in _FORBIDDEN_EXACT_BASENAMES:
            raise ForbiddenEndpointError(
                f"Blocked forbidden FruitSys endpoint ({method.upper()} {url_or_path!r} -> {norm_path!r}): "
                f"exact blacklist match {token!r}"
            )
        for pat in _FORBIDDEN_BASENAME_PATTERNS:
            if pat.fullmatch(token):
                raise ForbiddenEndpointError(
                    f"Blocked forbidden FruitSys endpoint ({method.upper()} {url_or_path!r} -> {norm_path!r}): "
                    f"matched pattern {pat.pattern!r}"
                )


def is_safe_fruitsys_path(method: str, url_or_path: str) -> bool:
    """Return True if the FruitSys path passes `assert_safe_fruitsys_path`, False if blacklisted."""
    try:
        assert_safe_fruitsys_path(method, url_or_path)
    except ForbiddenEndpointError:
        return False
    return True


@dataclass(frozen=True, slots=True)
class EndpointSpec:
    """Declarative specification for a FruitSys read endpoint."""

    name: str
    path: str | None
    category: str  # master | recipe | snapshot | stock_doc | sales | pending_sales | pending_stock
    target_table: str
    response_format: str = "json"  # json | html_griddata | html_kendo_datasource
    http_method: str = "GET"  # GET | POST (strictly read-only query forms/AJAX)
    per_restaurant: bool = False
    per_workday: bool = False
    default_params: dict[str, Any] = field(default_factory=dict)
    extra_param_grid: dict[str, tuple[Any, ...]] = field(default_factory=dict)
    verified: bool = True
    non_fatal: bool = False
    discovered_path: str | None = None
    description: str = ""

    @property
    def is_configured(self) -> bool:
        return bool(self.path and self.path.strip())


# ============================================================================
# VERIFIED MASTER ENDPOINTS (14) -> Real `order-app-db` fruitsys.* tables
# ============================================================================

MASTER_ENDPOINTS: tuple[EndpointSpec, ...] = (
    EndpointSpec(
        name="afa_query",
        path="/raktar/afa_query.php",
        category="master",
        target_table="fruitsys.vat",
        description="VAT rates master -> fruitsys.vat",
    ),
    EndpointSpec(
        name="raktarak",
        path="/raktar/raktarak.php",
        category="master",
        target_table="fruitsys.warehouses",
        response_format="html_kendo_datasource",
        description="Warehouses master (HTML Kendo dataSource.data) -> fruitsys.warehouses",
    ),
    EndpointSpec(
        name="alapanyagcsoportok",
        path="/raktar/alapanyagcsoportok.php",
        category="master",
        target_table="fruitsys.ingredient_groups",
        response_format="html_kendo_datasource",
        description="Ingredient groups master (HTML Kendo dataSource.data) -> fruitsys.ingredient_groups",
    ),
    EndpointSpec(
        name="alapanyag_query",
        path="/raktar/alapanyag_query.php",
        category="master",
        target_table="fruitsys.ingredients",
        description="Ingredients master -> fruitsys.ingredients (PK id)",
    ),
    EndpointSpec(
        name="alapanyag_vonalkod_query",
        path="/raktar/alapanyag_vonalkod_query.php",
        category="master",
        target_table="fruitsys.ingredient_barcodes",
        description="Ingredient barcodes / packaging master -> fruitsys.ingredient_barcodes",
    ),
    EndpointSpec(
        name="kiszereles_query",
        path="/raktar/kiszereles_query.php",
        category="master",
        target_table="fruitsys.units",
        per_restaurant=True,
        description="Units / packaging conversions per restaurant (etterem=1..4) -> fruitsys.units",
    ),
    EndpointSpec(
        name="szallitok",
        path="/raktar/szallitok.php",
        category="master",
        target_table="fruitsys.suppliers",
        response_format="html_kendo_datasource",
        description="Suppliers master (HTML Kendo dataSource.data) -> fruitsys.suppliers",
    ),
    EndpointSpec(
        name="partneralapanyagmaster",
        path="/raktar/partneralapanyagmaster.php",
        category="master",
        target_table="fruitsys.supplier_items",
        description="Supplier-ingredient catalog mapping -> fruitsys.supplier_items",
    ),
    EndpointSpec(
        name="rendelesi_szint_master",
        path="/raktar/rendelesi_szint_master.php",
        category="master",
        target_table="fruitsys.reorder_levels",
        per_restaurant=True,
        description="Reorder min/max levels per restaurant (etterem=1..4) -> fruitsys.reorder_levels",
    ),
    EndpointSpec(
        name="termekkategoria_master",
        path="/raktar/termekkategoria_master.php",
        category="master",
        target_table="fruitsys.product_categories",
        per_restaurant=True,
        description="POS product categories per restaurant (etterem=1..4) -> fruitsys.product_categories",
    ),
    EndpointSpec(
        name="termek_query",
        path="/raktar/termek_query.php",
        category="master",
        target_table="fruitsys.products",
        per_restaurant=True,
        description="POS products per restaurant (etterem=1..4) -> fruitsys.products",
    ),
    EndpointSpec(
        name="termekar_query",
        path="/raktar/termekar_query.php",
        category="master",
        target_table="fruitsys.product_prices",
        per_restaurant=True,
        description="POS product prices per restaurant (etterem=1..4) -> fruitsys.product_prices",
    ),
    EndpointSpec(
        name="modositocsop_query",
        path="/raktar/modositocsop_query.php",
        category="master",
        target_table="fruitsys.modifier_groups",
        per_restaurant=True,
        description="Modifier groups per restaurant (etterem=1..4) -> fruitsys.modifier_groups",
    ),
    EndpointSpec(
        name="modosito_query",
        path="/raktar/modosito_query.php",
        category="master",
        target_table="fruitsys.modifiers",
        per_restaurant=True,
        description="Modifiers per restaurant (etterem=1..4) -> fruitsys.modifiers",
    ),
)

# ============================================================================
# VERIFIED RECIPE ENDPOINT (1) -> 1-based positive pagination (size=5000)
# ============================================================================

RECIPE_ENDPOINTS: tuple[EndpointSpec, ...] = (
    EndpointSpec(
        name="recepturatetelek_query",
        path="/raktar/recepturatetelek_query.php",
        category="recipe",
        target_table="fruitsys.recipe_lines",
        per_restaurant=True,
        default_params={"pageIndex": 1, "size": 5000},
        description=(
            "BOM recipe lines per restaurant (etterem=1..4, 1-based positive pagination pageIndex=1&size=5000) "
            "-> fruitsys.recipe_lines (+ optional SCD2 fruitsys.recipe_versions)"
        ),
    ),
)

# ============================================================================
# VERIFIED DAILY SNAPSHOT ENDPOINTS (3)
# ============================================================================

SNAPSHOT_ENDPOINTS: tuple[EndpointSpec, ...] = (
    EndpointSpec(
        name="beszerzesiarlista",
        path="/raktar/beszerzesiarlista.php",
        category="snapshot",
        target_table="fruitsys.purchase_prices",
        response_format="html_kendo_datasource",
        description="Daily purchase price list snapshot (HTML Kendo dataSource.data) -> fruitsys.purchase_prices",
    ),
    EndpointSpec(
        name="kalkulacios_query",
        path="/raktar/kalkulacios_query.php",
        category="snapshot",
        target_table="fruitsys.cost_calc",
        per_restaurant=True,
        extra_param_grid={"tipus": ("1", "2")},
        non_fatal=True,
        description=(
            "Daily recipe cost calculation per restaurant -> fruitsys.cost_calc "
            "(non-fatal: live probe returns HTTP 500 on simple GET; logged to sync_errors without aborting run)"
        ),
    ),
    EndpointSpec(
        name="keszlet",
        path="/raktar/keszlet.php",
        category="snapshot",
        target_table="fruitsys.daily_stock_snapshots",
        response_format="html_griddata",
        http_method="POST",
        default_params={
            "kiszt": "0",
            "raktarankent": "1",
        },
        description=(
            "Daily book stock snapshot via live-verified POST /raktar/keszlet.php "
            "{storage: <wh_id>, date: 'YYYY-MM-DD 23:59', kiszt: '0', raktarankent: '1'} "
            "-> var griddata = [...] -> fruitsys.daily_stock_snapshots + fruitsys.stock_levels"
        ),
    ),
)

# ============================================================================
# VERIFIED STOCK DOCUMENT ENDPOINTS (2) -> 1-based pagination
# ============================================================================

STOCK_DOC_ENDPOINTS: tuple[EndpointSpec, ...] = (
    EndpointSpec(
        name="tranzakcio_lista",
        path="/raktar/tranzakcio_lista.php",
        category="stock_doc",
        target_table="fruitsys.stock_docs",
        default_params={"pageIndex": 1, "size": 2000},
        description=(
            "Stock document headers with 1-based pagination (pageIndex=1..N, size=2000) "
            "and 110-day backdating delta scan -> fruitsys.stock_docs"
        ),
    ),
    EndpointSpec(
        name="tranzakcio_tetel",
        path="/raktar/tranzakcio_tetel.php",
        category="stock_doc",
        target_table="fruitsys.stock_doc_lines",
        default_params={"pageIndex": 1, "size": 500},
        description=(
            "Stock document line items fetched selectively for new/changed headers "
            "(masterfilter=<tranzakciolistaid>, pageIndex=1..N, size=500) -> fruitsys.stock_doc_lines"
        ),
    ),
)

# ============================================================================
# LIVE-VERIFIED POS SALES ENDPOINTS (3)
# ============================================================================

CONFIRMED_SALES_ENDPOINTS: tuple[EndpointSpec, ...] = (
    EndpointSpec(
        name="workdays",
        path="/raktar/munkanapvalasztas_munkanapfeltolt.php",
        category="sales",
        target_table="fruitsys.workdays",
        http_method="POST",
        per_restaurant=True,
        verified=True,
        discovered_path="/raktar/munkanapvalasztas_munkanapfeltolt.php",
        default_params={"irany": 0},
        description=(
            "LIVE-VERIFIED: POST /raktar/munkanapvalasztas_munkanapfeltolt.php "
            "{etteid: <1..4>, irany: 0, ev: <year>, honap: <month>} -> fruitsys.workdays"
        ),
    ),
    EndpointSpec(
        name="receipts",
        path="/raktar/szamlalista20_master.php",
        category="sales",
        target_table="fruitsys_raw.receipts",
        http_method="GET",
        per_restaurant=True,
        per_workday=True,
        verified=True,
        discovered_path="/raktar/szamlalista20_master.php",
        default_params={
            "tipus": 1,
            "valtas": 0,
            "size": 500,
        },
        description=(
            "LIVE-VERIFIED: GET /raktar/szamlalista20_master.php "
            "(tipus=1, valtas=0, etterem=<1..4>, idoszak=-1,<munkanapid>, munkakezd, munkaveg, pageIndex, size=500, storno=0|1) "
            "-> fruitsys_raw.receipts (with afa* preserved in extra) + fruitsys.receipt_lines"
        ),
    ),
    EndpointSpec(
        name="receipt_payments",
        path="/raktar/szamlalista_master.php",
        category="sales",
        target_table="fruitsys_raw.pages",
        http_method="GET",
        per_restaurant=True,
        per_workday=False,
        verified=True,
        discovered_path="/raktar/szamlalista_master.php",
        default_params={"tipus": 2},
        description="LIVE-VERIFIED: Per-receipt payment breakdown GET /raktar/szamlalista_master.php?etterem=<rid>&szamlakid=<id>&tipus=2",
    ),
)

# ============================================================================
# LIVE-CONFIRMED REPORT ENDPOINTS (optional / pluggable via override)
# Exact paths & HTTP methods recorded from live read-only probe; kept disabled by
# default (`path=None`) so core daily sync runs fast and strictly deterministic.
# ============================================================================

PENDING_ENDPOINTS: tuple[EndpointSpec, ...] = (
    EndpointSpec(
        name="daily_closing_payments",
        path=None,
        category="pending_sales",
        target_table="fruitsys_raw.pages",
        http_method="POST",
        per_restaurant=True,
        per_workday=True,
        verified=False,
        discovered_path="/raktar/zaras/osszevont.php",
        default_params={"alt_paths": ["/raktar/zaras/penznemenkenti.php", "/raktar/fizetesbontas_master.php"]},
        description=(
            "Live-confirmed report endpoint: POST /raktar/zaras/osszevont.php "
            "(alt: /raktar/zaras/penznemenkenti.php, /raktar/fizetesbontas_master.php)"
        ),
    ),
    EndpointSpec(
        name="product_modifier_sales",
        path=None,
        category="pending_sales",
        target_table="fruitsys_raw.pages",
        http_method="GET",
        per_restaurant=True,
        per_workday=True,
        verified=False,
        discovered_path="/raktar/termek_forgalomfr_master.php",
        default_params={"modifier_path": "/raktar/modosito_master.php", "modifier_method": "POST"},
        description=(
            "Live-confirmed report endpoints: GET /raktar/termek_forgalomfr_master.php & "
            "POST /raktar/modosito_master.php"
        ),
    ),
    EndpointSpec(
        name="channel_delivery_sales",
        path=None,
        category="pending_sales",
        target_table="fruitsys_raw.pages",
        http_method="POST",
        per_restaurant=True,
        per_workday=True,
        verified=False,
        discovered_path="/raktar/zaras/ertekesites_csatornankent.php",
        default_params={"alt_paths": ["/raktar/wolt_rendelesek_master.php", "/raktar/netpincer_master.php"]},
        description=(
            "Live-confirmed report endpoints: POST /raktar/zaras/ertekesites_csatornankent.php, "
            "GET /raktar/wolt_rendelesek_master.php, GET /raktar/netpincer_master.php"
        ),
    ),
    EndpointSpec(
        name="stock_movements_usage",
        path=None,
        category="pending_stock",
        target_table="fruitsys_raw.pages",
        http_method="GET",
        per_restaurant=True,
        per_workday=True,
        verified=False,
        discovered_path="/raktar/amozgas_master.php",
        default_params={"params_hint": ["osszegzes", "workdayfrom", "workdayto", "kisztip"]},
        description="Live-confirmed report endpoint: GET /raktar/amozgas_master.php",
    ),
)

ALL_DEFAULT_ENDPOINTS: tuple[EndpointSpec, ...] = (
    MASTER_ENDPOINTS
    + RECIPE_ENDPOINTS
    + SNAPSHOT_ENDPOINTS
    + STOCK_DOC_ENDPOINTS
    + CONFIRMED_SALES_ENDPOINTS
    + PENDING_ENDPOINTS
)


class EndpointRegistry:
    """Registry of FruitSys endpoints with JSON/file override support."""

    def __init__(self, specs: tuple[EndpointSpec, ...] = ALL_DEFAULT_ENDPOINTS) -> None:
        self._endpoints: dict[str, EndpointSpec] = {spec.name: spec for spec in specs}

    def get(self, name: str) -> EndpointSpec:
        return self._endpoints[name]

    def by_category(self, category: str) -> list[EndpointSpec]:
        return [spec for spec in self._endpoints.values() if spec.category == category]

    def all(self) -> list[EndpointSpec]:
        return list(self._endpoints.values())

    def apply_overrides(
        self,
        override_json: str | None = None,
        override_file: str | Path | None = None,
        overrides_dict: dict[str, Any] | None = None,
    ) -> None:
        """Apply endpoint path/parameter overrides from JSON string, file, or dict."""
        merged: dict[str, Any] = {}
        if override_file:
            path = Path(override_file)
            if path.is_file():
                merged.update(json.loads(path.read_text(encoding="utf-8")))
        if override_json:
            merged.update(json.loads(override_json))
        if overrides_dict:
            merged.update(overrides_dict)

        for name, cfg in merged.items():
            if isinstance(cfg, str):
                cfg = {"path": cfg}
            override_path = cfg.get("path")
            if override_path:
                assert_safe_fruitsys_path(str(cfg.get("http_method", "GET")), str(override_path))
            if name in self._endpoints:
                current = self._endpoints[name]
                new_default_params = dict(current.default_params)
                if "default_params" in cfg and isinstance(cfg["default_params"], dict):
                    new_default_params.update(cfg["default_params"])
                self._endpoints[name] = replace(
                    current,
                    path=cfg.get("path", current.path),
                    response_format=cfg.get("response_format", current.response_format),
                    http_method=cfg.get("http_method", current.http_method),
                    per_restaurant=cfg.get("per_restaurant", current.per_restaurant),
                    per_workday=cfg.get("per_workday", current.per_workday),
                    default_params=new_default_params,
                    verified=cfg.get("verified", bool(cfg.get("path", current.path))),
                )
            else:
                self._endpoints[name] = EndpointSpec(
                    name=name,
                    path=cfg.get("path"),
                    category=cfg.get("category", "pending_sales"),
                    target_table=cfg.get("target_table", "fruitsys_raw.pages"),
                    response_format=cfg.get("response_format", "json"),
                    http_method=cfg.get("http_method", "GET"),
                    per_restaurant=bool(cfg.get("per_restaurant", False)),
                    per_workday=bool(cfg.get("per_workday", False)),
                    default_params=dict(cfg.get("default_params", {})),
                    verified=bool(cfg.get("path")),
                    description=cfg.get("description", "Custom override endpoint"),
                )
