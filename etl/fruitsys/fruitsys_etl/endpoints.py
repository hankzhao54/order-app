"""FruitSys endpoint catalog aligned 100% with real order-app-db (23 fruitsys.* + 2 fruitsys_raw.* tables).

Includes endpoints newly confirmed by mining historical captures from `fruitsys_raw.pages`:
- CONFIRMED: `workdays` (`/raktar/munkanapvalasztas_munkanapfeltolt.php` + `var honapok` in `/raktar/szamlalista20.php`)
- CONFIRMED: `receipts` (`/raktar/szamlalista20_master.php` with full query params & `nyomtatkep`/`afa*` fields)
- CONFIRMED: `receipt_payments` (`/raktar/szamlalista_master.php?tipus=2`)
- CONFIRMED: `keszlet.php` historical/per-warehouse POST form params (`storage`, `date`, `kiszt`, `raktarankent`)
- CONFIRMED: `tranzakcio_tetel.php` real Kendo param (`masterfilter=<tranzakciolistaid>`, `pageIndex=-1`, `size=-1`)
- PATHS MINED (params still require live verification before enabling):
  - `daily_closing_payments`: `/raktar/zaras/penznemenkenti.php` (alt `/raktar/fizetesbontas_master.php`, `/raktar/zaras/osszevont.php`)
  - `product_modifier_sales`: `/raktar/termek_forgalomfr_master.php` & `/raktar/modosito_master.php`
  - `channel_delivery_sales`: `/raktar/zaras/ertekesites_csatornankent.php` (alt `/raktar/wolt_rendelesek_master.php`, `/raktar/netpincer_master.php`)
  - `stock_movements_usage`: `/raktar/amozgas_master.php` (partial params `osszegzes`, `workdayfrom`, `workdayto`, `kisztip`)
"""

from __future__ import annotations

import json
from dataclasses import dataclass, field, replace
from pathlib import Path
from typing import Any


@dataclass(frozen=True, slots=True)
class EndpointSpec:
    """Declarative specification for a FruitSys read endpoint."""

    name: str
    path: str | None
    category: str  # master | recipe | snapshot | stock_doc | sales | pending_sales | pending_stock
    target_table: str
    response_format: str = "json"  # json | html_griddata | html_honapok
    http_method: str = "GET"  # GET | POST (strictly read-only query forms/AJAX)
    per_restaurant: bool = False
    per_workday: bool = False
    default_params: dict[str, Any] = field(default_factory=dict)
    extra_param_grid: dict[str, tuple[Any, ...]] = field(default_factory=dict)
    verified: bool = True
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
        description="Warehouses / sites master -> fruitsys.warehouses (includes Bistro=2, Tigris=3, Neo=5, TiKk=7, Time Out Market=11)",
    ),
    EndpointSpec(
        name="alapanyagcsoportok",
        path="/raktar/alapanyagcsoportok.php",
        category="master",
        target_table="fruitsys.ingredient_groups",
        description="Ingredient groups master -> fruitsys.ingredient_groups",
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
        description="Suppliers master -> fruitsys.suppliers",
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
# VERIFIED RECIPE ENDPOINT (1) -> fruitsys.recipe_lines + SCD2 recipe_versions
# ============================================================================

RECIPE_ENDPOINTS: tuple[EndpointSpec, ...] = (
    EndpointSpec(
        name="recepturatetelek_query",
        path="/raktar/recepturatetelek_query.php",
        category="recipe",
        target_table="fruitsys.recipe_lines",
        per_restaurant=True,
        description="BOM recipe lines per restaurant (etterem=1..4) -> fruitsys.recipe_lines + SCD2 fruitsys.recipe_versions",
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
        description="Daily purchase price list snapshot -> fruitsys.purchase_prices",
    ),
    EndpointSpec(
        name="kalkulacios_query",
        path="/raktar/kalkulacios_query.php",
        category="snapshot",
        target_table="fruitsys.cost_calc",
        per_restaurant=True,
        extra_param_grid={"tipus": ("1", "2")},
        description="Daily recipe cost calculation per restaurant (etterem=1..4, tipus=1|2) -> fruitsys.cost_calc",
    ),
    EndpointSpec(
        name="keszlet",
        path="/raktar/keszlet.php",
        category="snapshot",
        target_table="fruitsys.stock_levels",
        response_format="html_griddata",
        default_params={
            "kiszt": "1",
            "raktarankent": "1",
        },
        description=(
            "Daily book stock snapshot embedded as JS `var griddata = [...]` -> fruitsys.stock_levels "
            "(+ optional 012 fruitsys.daily_stock_snapshots). Historical/per-warehouse POST params "
            "confirmed from _disc_keszlet*: storage=<csv>, date='YYYY-MM-DD HH:MM:SS', kiszt=0|1|2, raktarankent=0|1"
        ),
    ),
)

# ============================================================================
# VERIFIED STOCK DOCUMENT ENDPOINTS (2)
# ============================================================================

STOCK_DOC_ENDPOINTS: tuple[EndpointSpec, ...] = (
    EndpointSpec(
        name="tranzakcio_lista",
        path="/raktar/tranzakcio_lista.php",
        category="stock_doc",
        target_table="fruitsys.stock_docs",
        description="Stock document headers (supports 110-day backdating delta scan) -> fruitsys.stock_docs",
    ),
    EndpointSpec(
        name="tranzakcio_tetel",
        path="/raktar/tranzakcio_tetel.php",
        category="stock_doc",
        target_table="fruitsys.stock_doc_lines",
        default_params={"pageIndex": -1, "size": -1},
        description=(
            "Stock document line items fetched selectively for new/changed headers -> fruitsys.stock_doc_lines "
            "(confirmed Kendo param from tranzakciok.php: masterfilter=<tranzakciolistaid>)"
        ),
    ),
)

# ============================================================================
# NEWLY CONFIRMED POS SALES ENDPOINTS (mined from fruitsys_raw.pages captures!)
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
        default_params={"page_path": "/raktar/szamlalista20.php"},
        description=(
            "CONFIRMED #1a (from _discovery3/_discovery4): Munkanapok per restaurant via "
            "embedded `var honapok` on /raktar/szamlalista20.php + POST /raktar/munkanapvalasztas_munkanapfeltolt.php "
            "{etteid, irany: 1|2, ev, honap} -> fruitsys.workdays"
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
            "valtas": 4,
            "kedvezmenyszuro": 0,
            "termekszuro": "",
            "pincerszur": 0,
            "pincerszur2": 0,
            "pultszur": 0,
            "penzszur": -1,
            "asztalszur": 0,
            "ugyfelszur": 0,
            "vipcsoportszur": 0,
            "size": 50,
            "storno": 0,
        },
        description=(
            "CONFIRMED #1b (from _cap/_sample_szamla): POS receipts + nyomtatkep lines + afa* -> "
            "fruitsys_raw.receipts + parsed fruitsys.receipt_lines (sliced by etterem x idoszak=-1,<munkanapid>)"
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
        description=(
            "CONFIRMED #1c (from _cap2/wolt_rendelesek/netpincer): Per-receipt payment breakdown "
            "GET /raktar/szamlalista_master.php?etterem=<rid>&szamlakid=<id>&tipus=2"
        ),
    ),
)

# ============================================================================
# REMAINING 4 PENDING PLUGGABLE ENDPOINTS
# Paths were mined from legacy_discovery_dump.txt (`discovered_path`), while exact
# runtime query params still require live verification before default activation.
# Enable via FRUITSYS_ENDPOINTS_OVERRIDE_JSON or single-line path edit once verified.
# ============================================================================

PENDING_ENDPOINTS: tuple[EndpointSpec, ...] = (
    EndpointSpec(
        name="daily_closing_payments",
        path=None,  # Mined path: /raktar/zaras/penznemenkenti.php (alt /raktar/fizetesbontas_master.php); params need live check
        category="pending_sales",
        target_table="fruitsys_raw.pages",
        per_restaurant=True,
        per_workday=True,
        verified=False,
        discovered_path="/raktar/zaras/penznemenkenti.php",
        description=(
            "Pending #2 (path mined from lekerdezes.php/fizetesbontas.php, params need live check): "
            "Napi zárások / Pénznemenkénti forgalom (alt: /raktar/fizetesbontas_master.php, /raktar/zaras/osszevont.php)"
        ),
    ),
    EndpointSpec(
        name="product_modifier_sales",
        path=None,  # Mined paths: /raktar/termek_forgalomfr_master.php & /raktar/modosito_master.php; params need live check
        category="pending_sales",
        target_table="fruitsys_raw.pages",
        per_restaurant=True,
        per_workday=True,
        verified=False,
        discovered_path="/raktar/termek_forgalomfr_master.php",
        description=(
            "Pending #3 (path mined from termek_forgalomfr.php/modosito_forgalom.php, params need live check): "
            "Termék forgalom (/raktar/termek_forgalomfr_master.php) & Módosító forgalom (/raktar/modosito_master.php)"
        ),
    ),
    EndpointSpec(
        name="channel_delivery_sales",
        path=None,  # Mined path: /raktar/zaras/ertekesites_csatornankent.php (alt wolt_rendelesek_master.php / netpincer_master.php)
        category="pending_sales",
        target_table="fruitsys_raw.pages",
        per_restaurant=True,
        per_workday=True,
        verified=False,
        discovered_path="/raktar/zaras/ertekesites_csatornankent.php",
        description=(
            "Pending #4 (path mined from ertekesites_csatornankent.php/wolt_rendelesek.php/netpincer.php, params need live check): "
            "Értékesítés csatornánként (Foodora / Wolt / dine-in)"
        ),
    ),
    EndpointSpec(
        name="stock_movements_usage",
        path=None,  # Mined path: /raktar/amozgas_master.php (partial params osszegzes/workdayfrom/workdayto/kisztip); full params need live check
        category="pending_stock",
        target_table="fruitsys_raw.pages",
        per_restaurant=True,
        per_workday=True,
        verified=False,
        discovered_path="/raktar/amozgas_master.php",
        description=(
            "Pending #5 (path mined from amozgas.php, full params & fogyas3.php need live check): "
            "Alapanyag mozgás / Fogyás (/raktar/amozgas_master.php)"
        ),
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
