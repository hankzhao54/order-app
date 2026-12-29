"""Parsers for FruitSys Hungarian decimals, dates, Kendo JSON, HTML Kendo `dataSource.data`,
`keszlet.php` `var griddata`, `var honapok` workdays, `nyomtatkep` receipt lines, and canonical hashes.

Aligned 100% with real `order-app-db` `fruitsys.*` (23 tables + `daily_stock_snapshots`)
and `fruitsys_raw.*` (2 tables).
"""

from __future__ import annotations

import hashlib
import json
import math
import re
import unicodedata
import uuid
from dataclasses import dataclass, field
from datetime import date, datetime, timezone
from decimal import Decimal, InvalidOperation, ROUND_HALF_UP
from typing import Any
from zoneinfo import ZoneInfo

from fruitsys_etl.client import is_login_html
from fruitsys_etl.exceptions import LoginRequiredError, ParseError

BUDAPEST_TZ = ZoneInfo("Europe/Budapest")

_KENDO_DATE_RE = re.compile(r"/Date\((-?\d+)(?:[+-]\d{4})?\)/")
_GRIDDATA_ASSIGN_RE = re.compile(r"(?:var|let|const)?\s*griddata\s*=\s*", re.IGNORECASE)
_HONAPOK_ASSIGN_RE = re.compile(r"(?:var|let|const)?\s*honapok\s*=\s*", re.IGNORECASE)
_KENDO_DATASOURCE_RE = re.compile(r"""["']?dataSource["']?\s*:\s*\{""", re.IGNORECASE)
_KENDO_DATA_ARRAY_RE = re.compile(r"""["']?data["']?\s*:\s*\[""", re.IGNORECASE)
_CURRENCY_SUFFIX_RE = re.compile(r"\s*(?:ft|huf)\s*$", re.IGNORECASE)
_WHITESPACE_RE = re.compile(r"[\s\u00a0\u202f]+")

# Exact keys already stored in dedicated columns of `fruitsys_raw.receipts`
# NOTE: `afa*` keys (e.g. `afa1_1_27`, `afa5_1_27`, `afa1_1_5`, `afa2_1_27`) are intentionally NOT
# in this set so EVERY `afa*` key is preserved inside `fruitsys_raw.receipts.extra` JSONB
# for `analytics.mv_sales_daily` Nettó revenue calculation!
_RECEIPT_TOP_LEVEL_KEYS = frozenset(
    {
        "etterem",
        "szamlakid",
        "szamlaid",
        "nyugtaid",
        "id",
        "munkanapid",
        "datum",
        "kezdoido",
        "vegosszeg",
        "szamla_vegosszeg",
        "brutto",
        "brutto_osszeg",
        "osszeg",
        "kedvezmeny",
        "szervizdij",
        "borravalo",
        "borravaloosszeg",
        "koltseg",
        "asztal",
        "asztalnev",
        "helyszin",
        "helyszinnev",
        "vendegszam",
        "userid",
        "user_nev",
        "unev",
        "felutok",
        "felutouserek",
        "gep_id",
        "nktakrsz",
        "vip",
        "vipcsoport",
        "ugyfelid",
        "storno",
        "sztorno",
        "is_storno",
        "lines",
        "nyomtatkep",
        "tetelek",
    }
)


def terminal_prefix_of(numeric_id: int) -> str:
    """Return the terminal prefix bucket for FruitSys POS IDs (szamlakid / munkanapid).

    Real order-app-db IDs encode terminal numbers in the 100M digit:
      - 100093038 -> "1"
      - 200000013 -> "2"
      - 400019254 -> "4"
      - 900000003 -> "9"
      - 9001      -> "0"
    """
    return str(abs(int(numeric_id)) // 100_000_000)


def _fold_ascii(text: str) -> str:
    norm = unicodedata.normalize("NFKD", text)
    return "".join(ch for ch in norm if not unicodedata.combining(ch)).strip().lower()


def to_huf_int(value: Decimal | int | None, *, default: int = 0) -> int:
    """Round a Decimal monetary value to integer HUF (Ft) using standard half-up rounding."""
    if value is None:
        return default
    if isinstance(value, int) and not isinstance(value, bool):
        return value
    return int(Decimal(value).quantize(Decimal("1"), rounding=ROUND_HALF_UP))


def parse_hu_decimal(value: Any, *, default: Decimal | None = None) -> Decimal | None:
    """Parse Hungarian/standard decimal values cleanly into Decimal."""
    if value is None:
        return default
    if isinstance(value, bool):
        raise ParseError(f"Boolean is not a valid decimal: {value!r}")
    if isinstance(value, Decimal):
        if value.is_nan() or value.is_infinite():
            raise ParseError(f"Non-finite decimal: {value!r}")
        return value
    if isinstance(value, int):
        return Decimal(value)
    if isinstance(value, float):
        if math.isnan(value) or math.isinf(value):
            raise ParseError(f"Non-finite float: {value!r}")
        return Decimal(str(value))

    raw = str(value).strip()
    if not raw or raw in {"-", "--", "null", "None", "N/A", "n/a"}:
        return default

    cleaned = _CURRENCY_SUFFIX_RE.sub("", raw)
    cleaned = _WHITESPACE_RE.sub("", cleaned)

    if "e" in cleaned.lower():
        sci = cleaned.replace(",", ".")
        try:
            d = Decimal(sci)
        except InvalidOperation as exc:
            raise ParseError(f"Invalid scientific decimal value: {value!r}") from exc
        if d.is_nan() or d.is_infinite():
            raise ParseError(f"Non-finite decimal value: {value!r}")
        return d

    has_comma = "," in cleaned
    has_dot = "." in cleaned
    if has_comma and has_dot:
        if cleaned.rfind(",") > cleaned.rfind("."):
            cleaned = cleaned.replace(".", "").replace(",", ".")
        else:
            cleaned = cleaned.replace(",", "")
    elif has_comma:
        if cleaned.count(",") == 1:
            cleaned = cleaned.replace(",", ".")
        else:
            cleaned = cleaned.replace(",", "")

    try:
        d = Decimal(cleaned)
    except InvalidOperation as exc:
        raise ParseError(f"Invalid Hungarian decimal value: {value!r}") from exc
    if d.is_nan() or d.is_infinite():
        raise ParseError(f"Non-finite decimal value: {value!r}")
    return d


def parse_int(
    value: Any,
    *,
    required: bool = False,
    field_name: str = "field",
) -> int | None:
    if value is None or (isinstance(value, str) and not value.strip()):
        if required:
            raise ParseError(f"Missing required integer field: {field_name}")
        return None
    if isinstance(value, bool):
        raise ParseError(f"Invalid boolean for integer field {field_name}: {value!r}")
    if isinstance(value, int):
        return value
    raw = str(value).strip()
    try:
        return int(raw)
    except ValueError:
        dec = parse_hu_decimal(raw)
        if dec is not None and dec == dec.to_integral_value():
            return int(dec)
        raise ParseError(f"Invalid integer for {field_name}: {value!r}")


def parse_bool(value: Any, *, default: bool = False) -> bool:
    """Parse Hungarian/English boolean flags (e.g. 'Igen'/'Nem', 'true'/'false', '1'/'0', 'Aktív')."""
    if value is None:
        return default
    if isinstance(value, bool):
        return value
    if isinstance(value, (int, Decimal)):
        return bool(value)
    raw = str(value).strip().lower()
    if not raw:
        return default
    if raw in {
        "1",
        "true",
        "t",
        "yes",
        "y",
        "igen",
        "lezárt",
        "lezart",
        "closed",
        "active",
        "aktív",
        "aktiv",
    }:
        return True
    if raw in {
        "0",
        "false",
        "f",
        "no",
        "n",
        "nem",
        "nyitott",
        "open",
        "inactive",
        "inaktív",
        "inaktiv",
    }:
        return False
    return default


def parse_inactive_flag(value: Any, *, default: bool = False) -> bool:
    """Parse FruitSys `inaktiv` / `inactive` column accurately.

    In live `termek_query`, `"inaktiv": "Inaktív"` means `inactive=True`, whereas
    `"inaktiv": "Aktív"` means `inactive=False`.
    """
    if value is None:
        return default
    if isinstance(value, bool):
        return value
    if isinstance(value, (int, Decimal)):
        return bool(value)
    raw = str(value).strip().lower()
    if not raw:
        return default
    if raw in {"inaktív", "inaktiv", "inactive"}:
        return True
    if raw in {"aktív", "aktiv", "active"}:
        return False
    return parse_bool(value, default=default)


def parse_date(value: Any, *, required: bool = False, field_name: str = "date") -> date | None:
    if value is None or (isinstance(value, str) and not value.strip()):
        if required:
            raise ParseError(f"Missing required date field: {field_name}")
        return None
    if isinstance(value, datetime):
        return value.date()
    if isinstance(value, date):
        return value

    raw = str(value).strip()
    m = _KENDO_DATE_RE.fullmatch(raw)
    if m:
        ms = int(m.group(1))
        return datetime.fromtimestamp(ms / 1000.0, tz=timezone.utc).date()

    date_part = raw.split("T")[0].split(" ")[0].rstrip(".")
    for fmt in ("%Y-%m-%d", "%Y.%m.%d", "%Y/%m/%d", "%d.%m.%Y"):
        try:
            return datetime.strptime(date_part, fmt).date()
        except ValueError:
            continue

    raise ParseError(f"Invalid date for {field_name}: {value!r}")


def parse_timestamp(value: Any, *, default_tz: ZoneInfo | timezone = BUDAPEST_TZ) -> datetime | None:
    """Parse a FruitSys timestamp into a timezone-aware datetime (Europe/Budapest default)."""
    if value is None or (isinstance(value, str) and not value.strip()):
        return None
    if isinstance(value, datetime):
        return value if value.tzinfo else value.replace(tzinfo=default_tz)
    if isinstance(value, date):
        return datetime(value.year, value.month, value.day, 0, 0, 0, tzinfo=default_tz)
    raw = str(value).strip()
    m = _KENDO_DATE_RE.fullmatch(raw)
    if m:
        ms = int(m.group(1))
        return datetime.fromtimestamp(ms / 1000.0, tz=timezone.utc)
    try:
        dt = datetime.fromisoformat(raw.replace("Z", "+00:00"))
        return dt if dt.tzinfo else dt.replace(tzinfo=default_tz)
    except ValueError:
        for fmt in (
            "%Y-%m-%d %H:%M:%S",
            "%Y-%m-%d %H:%M",
            "%Y.%m.%d %H:%M:%S",
            "%Y.%m.%d. %H:%M:%S",
            "%Y-%m-%d",
            "%Y.%m.%d.",
            "%Y.%m.%d",
        ):
            try:
                return datetime.strptime(raw, fmt).replace(tzinfo=default_tz)
            except ValueError:
                continue
    return None


def parse_naive_budapest_timestamp(value: Any) -> datetime | None:
    """Parse timestamp into naive Europe/Budapest wall-clock datetime for `fruitsys_raw.receipts`."""
    dt = parse_timestamp(value, default_tz=BUDAPEST_TZ)
    if dt is None:
        return None
    return dt.astimezone(BUDAPEST_TZ).replace(tzinfo=None)


def _canonical_normalize(obj: Any) -> Any:
    if obj is None or isinstance(obj, (bool, int, str)):
        return obj
    if isinstance(obj, uuid.UUID):
        return str(obj)
    if isinstance(obj, Decimal):
        if obj == 0:
            return "0"
        normalized = format(obj.normalize(), "f")
        if "." in normalized:
            normalized = normalized.rstrip("0").rstrip(".")
        return normalized
    if isinstance(obj, float):
        if math.isnan(obj) or math.isinf(obj):
            raise ParseError(f"Cannot hash non-finite float: {obj!r}")
        return _canonical_normalize(Decimal(str(obj)))
    if isinstance(obj, datetime):
        return obj.isoformat()
    if isinstance(obj, date):
        return obj.isoformat()
    if isinstance(obj, dict):
        return {
            str(k): _canonical_normalize(v)
            for k, v in sorted(obj.items(), key=lambda kv: str(kv[0]))
        }
    if isinstance(obj, (list, tuple)):
        return [_canonical_normalize(item) for item in obj]
    return str(obj)


def canonical_payload_hash(payload: Any) -> str:
    """Deterministic SHA-256 hash over canonical sorted JSON representation."""
    normalized = _canonical_normalize(payload)
    encoded = json.dumps(
        normalized,
        sort_keys=True,
        ensure_ascii=False,
        separators=(",", ":"),
    ).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


def unwrap_kendo_rows(payload: Any) -> list[dict[str, Any]]:
    """Extract row list from FruitSys Kendo JSON responses."""
    if isinstance(payload, list):
        rows = payload
    elif isinstance(payload, dict):
        for key in ("data", "Data", "rows", "items", "d", "results", "munkanapok"):
            if key in payload and isinstance(payload[key], list):
                rows = payload[key]
                break
        else:
            raise ParseError(
                f"Expected JSON array or Kendo wrapper dict, got keys: {sorted(payload.keys())}"
            )
    else:
        raise ParseError(f"Expected JSON array or dict, got {type(payload).__name__}")

    result: list[dict[str, Any]] = []
    for idx, item in enumerate(rows):
        if not isinstance(item, dict):
            raise ParseError(f"Row at index {idx} is not a JSON object: {type(item).__name__}")
        result.append(item)
    return result


def _strip_js_trailing_commas(js_text: str) -> str:
    """Remove trailing commas before `]` or `}` outside string literals."""
    out: list[str] = []
    in_str: str | None = None
    escaped = False
    n = len(js_text)
    i = 0
    while i < n:
        ch = js_text[i]
        if in_str is not None:
            out.append(ch)
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == in_str:
                in_str = None
            i += 1
            continue

        if ch in ('"', "'"):
            in_str = ch
            out.append(ch)
            i += 1
            continue

        if ch == ",":
            j = i + 1
            while j < n and js_text[j] in " \t\r\n":
                j += 1
            if j < n and js_text[j] in "]}":
                i += 1
                continue

        out.append(ch)
        i += 1
    return "".join(out)


def _scan_balanced_from(text: str, start_idx: int, open_ch: str, close_ch: str, label: str) -> str:
    n = len(text)
    if start_idx >= n or text[start_idx] != open_ch:
        raise ParseError(f"Expected `{open_ch}` for `{label}`")

    depth = 0
    in_str: str | None = None
    escaped = False
    in_line_comment = False
    in_block_comment = False
    end_idx: int | None = None

    i = start_idx
    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""

        if in_line_comment:
            if ch == "\n":
                in_line_comment = False
            i += 1
            continue
        if in_block_comment:
            if ch == "*" and nxt == "/":
                in_block_comment = False
                i += 2
                continue
            i += 1
            continue

        if in_str is not None:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == in_str:
                in_str = None
            i += 1
            continue

        if ch == "/" and nxt == "/":
            in_line_comment = True
            i += 2
            continue
        if ch == "/" and nxt == "*":
            in_block_comment = True
            i += 2
            continue
        if ch in ('"', "'"):
            in_str = ch
            i += 1
            continue
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                end_idx = i + 1
                break
        i += 1

    if end_idx is None:
        raise ParseError(f"Unterminated `{label}` literal in HTML")
    return text[start_idx:end_idx]


def _extract_balanced_js_literal(
    html: str, assign_re: re.Pattern[str], open_ch: str, close_ch: str, label: str
) -> Any:
    match = assign_re.search(html)
    if not match:
        raise ParseError(f"Could not locate `{label}` in HTML")

    start_idx = match.end()
    n = len(html)
    while start_idx < n and html[start_idx] in " \t\r\n":
        start_idx += 1
    raw_literal = _scan_balanced_from(html, start_idx, open_ch, close_ch, label)
    cleaned = _strip_js_trailing_commas(raw_literal)
    try:
        return json.loads(cleaned)
    except json.JSONDecodeError as exc:
        raise ParseError(f"Failed to decode `{label}` JSON: {exc}") from exc


def extract_keszlet_griddata(html: str) -> list[dict[str, Any]]:
    """Extract `var griddata = [...]` JSON array from keszlet.php HTML safely."""
    if is_login_html(html, expect_json=False):
        raise LoginRequiredError("keszlet.php returned login form HTML instead of stock grid")

    parsed = _extract_balanced_js_literal(html, _GRIDDATA_ASSIGN_RE, "[", "]", "var griddata = [...]")
    if not isinstance(parsed, list):
        raise ParseError("keszlet.php griddata did not decode to a JSON array")

    rows: list[dict[str, Any]] = []
    for idx, item in enumerate(parsed):
        if not isinstance(item, dict):
            raise ParseError(f"keszlet.php griddata row {idx} is not an object")
        rows.append(item)
    return rows


def extract_kendo_datasource_data(body: str) -> list[dict[str, Any]]:
    """Extract rows from live FruitSys HTML pages (`raktarak.php`, `alapanyagcsoportok.php`,
    `szallitok.php`, `beszerzesiarlista.php`) that embed Kendo `"dataSource":{...,"data":[...]}`.

    Falls back cleanly to:
    1. Raw JSON response (if body starts with `[` or `{` and decodes as JSON),
    2. `var griddata = [...]` (if present in HTML).
    """
    stripped = body.lstrip()
    if stripped.startswith(("[", "{")):
        try:
            return unwrap_kendo_rows(json.loads(stripped))
        except (json.JSONDecodeError, ParseError):
            pass

    if is_login_html(body, expect_json=False):
        raise LoginRequiredError("Page returned login form HTML instead of Kendo dataSource")

    best_rows: list[dict[str, Any]] | None = None
    for ds_match in _KENDO_DATASOURCE_RE.finditer(body):
        ds_open = ds_match.end() - 1
        try:
            ds_block = _scan_balanced_from(body, ds_open, "{", "}", "dataSource")
        except ParseError:
            continue
        for data_match in _KENDO_DATA_ARRAY_RE.finditer(ds_block):
            arr_open = data_match.end() - 1
            try:
                raw_arr = _scan_balanced_from(ds_block, arr_open, "[", "]", "dataSource.data")
                parsed = json.loads(_strip_js_trailing_commas(raw_arr))
            except (ParseError, json.JSONDecodeError):
                continue
            if isinstance(parsed, list) and all(isinstance(x, dict) for x in parsed):
                if best_rows is None or len(parsed) > len(best_rows):
                    best_rows = parsed

    if best_rows is not None:
        return best_rows

    if _GRIDDATA_ASSIGN_RE.search(body):
        return extract_keszlet_griddata(body)

    raise ParseError("Could not locate Kendo `dataSource.data` array or `var griddata` in HTML")


def extract_honapok_workdays(html: str) -> dict[int, dict[str, Any]]:
    """Extract embedded `var honapok = {"1": {"ev": ..., "honap": ..., "munkanapok": [...]}, ...}`
    from `/raktar/szamlalista20.php` HTML.
    """
    if is_login_html(html, expect_json=False):
        raise LoginRequiredError("szamlalista20.php returned login form HTML")
    parsed = _extract_balanced_js_literal(html, _HONAPOK_ASSIGN_RE, "{", "}", "var honapok = {...}")
    if not isinstance(parsed, dict):
        raise ParseError("var honapok did not decode to a JSON object")
    out: dict[int, dict[str, Any]] = {}
    for k, v in parsed.items():
        rid = parse_int(k)
        if rid is not None and isinstance(v, dict):
            out[rid] = v
    return out


def _pick(row: dict[str, Any], *keys: str, default: Any = None) -> Any:
    for key in keys:
        if key in row and row[key] is not None:
            return row[key]
    return default


def _text(value: Any) -> str | None:
    if value is None:
        return None
    s = str(value).strip()
    return s if s else None


# ============================================================================
# Receipt `nyomtatkep` Text Parser -> `fruitsys.receipt_lines`
# ============================================================================


@dataclass(frozen=True, slots=True)
class ReceiptLineRecord:
    """Matches real `fruitsys.receipt_lines` (excluding GENERATED ALWAYS `line_total`)."""

    restaurant_id: int
    receipt_id: int
    line_no: int
    menu_ref: int | None
    qty: Decimal | None
    pct: Decimal | None
    unit_price: Decimal | None
    item: str
    is_sub: bool


def parse_receipt_lines_text(
    lines_text: str | None,
    *,
    restaurant_id: int,
    receipt_id: int,
) -> list[ReceiptLineRecord]:
    """Parse FruitSys `nyomtatkep` / `fruitsys_raw.receipts.lines` text into `fruitsys.receipt_lines`."""
    if not lines_text:
        return []

    records: list[ReceiptLineRecord] = []
    current_parent_line_no: int | None = None
    line_no = 0

    for raw_line in lines_text.replace("\r\n", "\n").replace("\r", "\n").split("\n"):
        if not raw_line.strip():
            continue
        line_no += 1

        if raw_line.startswith("~"):
            parts = raw_line[1:].split("~", 3)
            while len(parts) < 4:
                parts.append("")
            qty_raw, pct_raw, price_raw, item_raw = parts
            qty_clean = qty_raw.strip().rstrip("xX×")
            qty = parse_hu_decimal(qty_clean) if qty_clean else None
            pct = parse_hu_decimal(pct_raw.strip()) if pct_raw.strip() else None
            unit_price = parse_hu_decimal(price_raw.strip()) if price_raw.strip() else None

            is_sub = item_raw.startswith(" ") or (
                unit_price is None and current_parent_line_no is not None and qty is not None
            )
            item_name = item_raw.strip()
            if not is_sub:
                current_parent_line_no = line_no
                menu_ref = None
            else:
                menu_ref = current_parent_line_no

            records.append(
                ReceiptLineRecord(
                    restaurant_id=restaurant_id,
                    receipt_id=receipt_id,
                    line_no=line_no,
                    menu_ref=menu_ref,
                    qty=qty,
                    pct=pct,
                    unit_price=unit_price,
                    item=item_name,
                    is_sub=is_sub,
                )
            )
        else:
            is_sub = raw_line.startswith(" ")
            if not is_sub:
                current_parent_line_no = line_no
                menu_ref = None
            else:
                menu_ref = current_parent_line_no
            records.append(
                ReceiptLineRecord(
                    restaurant_id=restaurant_id,
                    receipt_id=receipt_id,
                    line_no=line_no,
                    menu_ref=menu_ref,
                    qty=Decimal("1"),
                    pct=Decimal("100"),
                    unit_price=None,
                    item=raw_line.strip(),
                    is_sub=is_sub,
                )
            )

    return records


def parse_receipt_lines_dicts(
    lines: list[dict[str, Any]],
    *,
    restaurant_id: int,
    receipt_id: int,
) -> list[ReceiptLineRecord]:
    """Convert structured receipt line dicts into `ReceiptLineRecord` rows."""
    out: list[ReceiptLineRecord] = []
    current_parent: int | None = None
    for idx, row in enumerate(lines, start=1):
        lno = parse_int(_pick(row, "line_no", "sorszam")) or idx
        qty = parse_hu_decimal(_pick(row, "qty", "mennyiseg", "darab"), default=Decimal("1"))
        pct = parse_hu_decimal(_pick(row, "pct", "szazalek"), default=Decimal("100"))
        unit_price = parse_hu_decimal(_pick(row, "unit_price", "egysegar", "ar", "brutto", "netto"))
        item_raw = str(_pick(row, "item", "nev", "termeknev", "megnevezes", default=""))
        is_sub = parse_bool(_pick(row, "is_sub", "altermek"), default=item_raw.startswith(" "))
        menu_ref = parse_int(_pick(row, "menu_ref"))
        if is_sub and menu_ref is None:
            menu_ref = current_parent
        elif not is_sub:
            current_parent = lno
        out.append(
            ReceiptLineRecord(
                restaurant_id=restaurant_id,
                receipt_id=receipt_id,
                line_no=lno,
                menu_ref=menu_ref,
                qty=qty,
                pct=pct,
                unit_price=unit_price,
                item=item_raw.strip(),
                is_sub=is_sub,
            )
        )
    return out


# ============================================================================
# Normalized Domain Records aligned 100% with real `order-app-db` + `012` DDL
# ============================================================================


@dataclass(frozen=True, slots=True)
class RecipeLineRecord:
    """Matches real `fruitsys.recipe_lines` + optional SCD2 `fruitsys.recipe_versions`."""

    fs_restaurant_id: int
    fs_product_id: int
    product_name: str | None
    category: str | None
    kind: str
    fs_ingredient_id: int | None
    fs_component_product_id: int | None
    ingredient_name: str | None
    unit: str | None
    qty: Decimal
    recipe_qty: Decimal | None
    sale_price: Decimal | None
    cost_net: Decimal | None
    cost_gross: Decimal | None
    payload_hash: str
    raw_payload: dict[str, Any]

    @property
    def business_key(self) -> tuple[int, int, str, int]:
        comp_id = (
            self.fs_ingredient_id
            if self.fs_ingredient_id is not None
            else (self.fs_component_product_id or 0)
        )
        return (self.fs_restaurant_id, self.fs_product_id, self.kind, comp_id)


def parse_recipe_line(raw: dict[str, Any], *, fs_restaurant_id: int) -> RecipeLineRecord:
    fs_product_id = parse_int(
        _pick(raw, "fs_product_id", "termekid", "termek_id", "receptid", "recept_id"),
        required=True,
        field_name="fs_product_id",
    )
    fs_component_product_id = parse_int(
        _pick(raw, "component_product_id", "altermekid", "sub_product_id")
    )
    fs_ingredient_id = parse_int(
        _pick(raw, "fs_ingredient_id", "alapanyagid", "alapanyag_id", "osszetevoid")
    )
    if fs_ingredient_id is None and fs_component_product_id is None:
        raise ParseError("Missing required component (fs_ingredient_id or component_product_id)")
    if fs_ingredient_id is not None and fs_component_product_id is not None:
        raise ParseError("Recipe line cannot set both ingredient and component_product")
    if fs_component_product_id is not None and fs_component_product_id == fs_product_id:
        raise ParseError("Recipe line cannot self-reference product_id")

    kind = str(_pick(raw, "kind", "tipus", "tipusnev", default="product")).strip().lower() or "product"
    qty = parse_hu_decimal(_pick(raw, "qty", "mennyiseg", "adag"))
    if qty is None or qty <= 0:
        raise ParseError(f"Recipe qty must be positive, got {qty!r}")

    recipe_qty = parse_hu_decimal(_pick(raw, "recipe_qty", "recept_mennyiseg", "receptmennyiseg", "brutto_mennyiseg"))
    product_name = _text(_pick(raw, "product_name", "termeknev", "nev"))
    category = _text(_pick(raw, "category", "kategoria", "kategorianev"))
    ingredient_name = _text(_pick(raw, "ingredient_name", "alapanyagnev", "osszetevonev"))
    unit = _text(_pick(raw, "unit", "me", "kiszerelesnev", "mertekegyseg"))
    sale_price = parse_hu_decimal(_pick(raw, "sale_price", "eladasiar", "ar"))
    cost_net = parse_hu_decimal(_pick(raw, "cost_net", "netto_koltseg", "netto_ar", "netto"))
    cost_gross = parse_hu_decimal(_pick(raw, "cost_gross", "brutto_koltseg", "brutto_ar", "brutto"))

    canonical_fields = {
        "fs_restaurant_id": fs_restaurant_id,
        "fs_product_id": fs_product_id,
        "fs_ingredient_id": fs_ingredient_id,
        "fs_component_product_id": fs_component_product_id,
        "kind": kind,
        "qty": qty,
        "recipe_qty": recipe_qty,
        "unit": unit,
    }
    return RecipeLineRecord(
        fs_restaurant_id=fs_restaurant_id,
        fs_product_id=fs_product_id,  # type: ignore[arg-type]
        product_name=product_name,
        category=category,
        kind=kind,
        fs_ingredient_id=fs_ingredient_id,
        fs_component_product_id=fs_component_product_id,
        ingredient_name=ingredient_name,
        unit=unit,
        qty=qty,
        recipe_qty=recipe_qty,
        sale_price=sale_price,
        cost_net=cost_net,
        cost_gross=cost_gross,
        payload_hash=canonical_payload_hash(canonical_fields),
        raw_payload=raw,
    )


@dataclass(frozen=True, slots=True)
class DailyStockSnapshotRecord:
    """Matches real deployed `fruitsys.daily_stock_snapshots` (PK snapshot_date, warehouse_id, ingredient_name)
    AND `fruitsys.stock_levels`.
    """

    snapshot_date: date
    at: datetime
    fs_warehouse_id: int
    fs_ingredient_id: int | None
    ingredient_name: str | None
    group_name: str | None
    book_qty: Decimal
    fifo_unit_cost: Decimal | None
    avg_unit_cost: Decimal | None
    last_unit_cost: Decimal | None
    book_value_net: Decimal | None
    vat_rate: Decimal | None
    unit_code: str | None
    dq_flag: str | None
    payload_hash: str
    raw_payload: dict[str, Any]

    @property
    def pk_ingredient_name(self) -> str:
        """Non-null ingredient_name satisfying PK (snapshot_date, warehouse_id, ingredient_name)."""
        if self.ingredient_name:
            return self.ingredient_name
        return f"#{self.fs_ingredient_id}" if self.fs_ingredient_id is not None else "unknown"

    @property
    def effective_unit_cost(self) -> Decimal:
        for val in (self.fifo_unit_cost, self.avg_unit_cost, self.last_unit_cost):
            if val is not None:
                return val
        return Decimal("0")

    @property
    def effective_value(self) -> Decimal:
        if self.book_value_net is not None:
            return self.book_value_net
        return self.book_qty * self.effective_unit_cost


def parse_daily_stock_snapshot(
    raw: dict[str, Any],
    *,
    snapshot_date: date,
    snapshot_at: datetime | None = None,
    default_warehouse_id: int | None = None,
) -> DailyStockSnapshotRecord:
    """Parse live `keszlet.php` `var griddata` rows (keys: `alapanyagcsoportnev`, `alapanyagnev`,
    `kiszerelesnev`, `afa_ertek`, `keszleten`, `fifoar`, `utolsoar`, `alapanyag_id`, `ertek`, `utertek`)
    as well as legacy aliases.
    """
    fs_warehouse_id = parse_int(
        _pick(raw, "fs_warehouse_id", "raktarid", "raktar_id", "warehouse_id", default=default_warehouse_id),
        required=True,
        field_name="fs_warehouse_id",
    )
    fs_ingredient_id = parse_int(
        _pick(raw, "alapanyag_id", "fs_ingredient_id", "alapanyagid", "id")
    )
    ingredient_name = _text(_pick(raw, "alapanyagnev", "ingredient_name", "nev", "megnevezes"))
    if fs_ingredient_id is None and not ingredient_name:
        raise ParseError("Missing both alapanyag_id and alapanyagnev on daily stock snapshot row")

    book_qty = parse_hu_decimal(_pick(raw, "keszleten", "book_qty", "keszlet", "mennyiseg", "zaro", "qty"))
    if book_qty is None:
        raise ParseError("Missing keszleten/keszlet/book_qty on daily stock snapshot row")

    group_name = _text(_pick(raw, "alapanyagcsoportnev", "group_name", "csoportnev", "alapanyagcsoport", "csoport"))
    fifo_unit_cost = parse_hu_decimal(_pick(raw, "fifoar", "fifo_unit_cost", "fifo_price", "fifo_ar", "fifo"))
    avg_unit_cost = parse_hu_decimal(_pick(raw, "elszamoloar", "avg_unit_cost", "atlagar", "atlag_ar", "egysegar"))
    last_unit_cost = parse_hu_decimal(_pick(raw, "utolsoar", "last_unit_cost", "last_price", "utolso_ar"))
    book_value_net = parse_hu_decimal(
        _pick(raw, "ertek", "utertek", "book_value_net", "value", "netto_ertek", "keszletertek")
    )
    vat_rate = parse_hu_decimal(_pick(raw, "afa_ertek", "vat_rate", "afa", "afakulcs"))
    unit_code = _text(_pick(raw, "kiszerelesnev", "unit_code", "unit", "me", "mertekegyseg"))

    at_ts = snapshot_at or datetime(
        snapshot_date.year, snapshot_date.month, snapshot_date.day, 23, 59, 0, tzinfo=BUDAPEST_TZ
    )

    canonical_fields = {
        "snapshot_date": snapshot_date,
        "fs_warehouse_id": fs_warehouse_id,
        "fs_ingredient_id": fs_ingredient_id,
        "ingredient_name": ingredient_name,
        "book_qty": book_qty,
        "fifo_unit_cost": fifo_unit_cost,
        "avg_unit_cost": avg_unit_cost,
        "last_unit_cost": last_unit_cost,
        "book_value_net": book_value_net,
        "vat_rate": vat_rate,
    }
    return DailyStockSnapshotRecord(
        snapshot_date=snapshot_date,
        at=at_ts,
        fs_warehouse_id=fs_warehouse_id,  # type: ignore[arg-type]
        fs_ingredient_id=fs_ingredient_id,
        ingredient_name=ingredient_name,
        group_name=group_name,
        book_qty=book_qty,
        fifo_unit_cost=fifo_unit_cost,
        avg_unit_cost=avg_unit_cost,
        last_unit_cost=last_unit_cost,
        book_value_net=book_value_net,
        vat_rate=vat_rate,
        unit_code=unit_code,
        dq_flag=None,
        payload_hash=canonical_payload_hash(canonical_fields),
        raw_payload=raw,
    )


@dataclass(frozen=True, slots=True)
class StockDocHeaderRecord:
    """Matches real `fruitsys.stock_docs`."""

    fs_doc_id: int
    doc_type: str
    at: datetime
    doc_date: date
    fs_supplier_id: int | None
    supplier_name: str | None
    to_warehouse_id: int | None
    from_warehouse_id: int | None
    net_total: Decimal | None
    gross_total: Decimal | None
    invoice_no: str | None
    note: str | None
    closed: bool
    payload_hash: str
    raw_payload: dict[str, Any]

    @property
    def fs_warehouse_id(self) -> int | None:
        return self.to_warehouse_id if self.to_warehouse_id is not None else self.from_warehouse_id


def parse_stock_doc_header(raw: dict[str, Any]) -> StockDocHeaderRecord:
    fs_doc_id = parse_int(
        _pick(raw, "tranzakciolistaid", "fs_doc_id", "id", "bizonylatid", "tranzakcioid"),
        required=True,
        field_name="fs_doc_id",
    )
    raw_doc_type = _pick(
        raw, "tranzakciotipus", "doc_type", "type", "tipus", "mozgastipus", "bizonylattipus", default="unknown"
    )
    doc_type = str(raw_doc_type).strip() or "unknown"

    raw_date = _pick(raw, "at", "datum", "doc_date", "bizonylatdatum", "teljesites")
    doc_date = parse_date(raw_date, required=True, field_name="doc_date")
    at_ts = parse_timestamp(raw_date) or datetime(
        doc_date.year, doc_date.month, doc_date.day, 0, 0, 0, tzinfo=BUDAPEST_TZ  # type: ignore[union-attr]
    )

    fs_supplier_id = parse_int(_pick(raw, "supplier_id", "fs_supplier_id", "partnerid", "szallitoid", "partner_id"))
    supplier_name = _text(_pick(raw, "supplier_name", "partnernev", "szallitonev"))
    to_wh = parse_int(
        _pick(raw, "to_warehouse_id", "celraktarid", "cel_raktar_id", "raktarba_id", "fs_warehouse_id", "raktarid", "raktar_id")
    )
    from_wh = parse_int(
        _pick(raw, "from_warehouse_id", "forras_raktarid", "raktarbol_id")
    )
    if to_wh is None and from_wh is not None:
        to_wh = from_wh

    net_total = parse_hu_decimal(_pick(raw, "total_net", "net_total", "netto", "netto_osszeg", "osszeg"))
    gross_total = parse_hu_decimal(_pick(raw, "total_gross", "gross_total", "brutto", "brutto_osszeg"))
    invoice_no = _text(_pick(raw, "invoice_no", "szamlaszam", "bizonylatszam", "doc_no", "hivatkozas"))
    note = _text(_pick(raw, "note", "megjegyzes"))
    closed = parse_bool(_pick(raw, "closed", "lezarva", "lezart"), default=False)

    return StockDocHeaderRecord(
        fs_doc_id=fs_doc_id,  # type: ignore[arg-type]
        doc_type=doc_type,
        at=at_ts,
        doc_date=doc_date,  # type: ignore[arg-type]
        fs_supplier_id=fs_supplier_id,
        supplier_name=supplier_name,
        to_warehouse_id=to_wh,
        from_warehouse_id=from_wh,
        net_total=net_total,
        gross_total=gross_total,
        invoice_no=invoice_no,
        note=note,
        closed=closed,
        payload_hash=canonical_payload_hash(raw),
        raw_payload=raw,
    )


@dataclass(frozen=True, slots=True)
class StockDocLineRecord:
    """Matches real `fruitsys.stock_doc_lines`."""

    fs_doc_id: int
    line_no: int
    doc_date: date
    fs_warehouse_id: int | None
    warehouse_name: str | None
    ingredient_name: str
    unit_code: str | None
    qty: Decimal
    unit_price_net: Decimal | None
    unit_price_gross: Decimal | None
    line_net: Decimal | None
    line_gross: Decimal | None
    vat_rate: Decimal | None
    dq_flag: str | None
    payload_hash: str
    raw_payload: dict[str, Any]


def parse_stock_doc_line(
    raw: dict[str, Any],
    *,
    fs_doc_id: int,
    default_line_no: int,
    default_doc_date: date,
    default_warehouse_id: int | None,
) -> StockDocLineRecord:
    line_no = parse_int(_pick(raw, "line_no", "sorszam", "tetelszam")) or default_line_no
    doc_date = parse_date(_pick(raw, "doc_date", "datum")) or default_doc_date
    fs_warehouse_id = parse_int(
        _pick(raw, "raktarid", "raktar_id", "warehouse_id", "fs_warehouse_id")
    )
    if fs_warehouse_id is None:
        fs_warehouse_id = default_warehouse_id
    warehouse_name = _text(_pick(raw, "raktarnev", "warehouse_name"))

    ingredient_name = str(
        _pick(raw, "alapanyag_neve", "alapanyagnev", "ingredient_name", "megnevezes", "nev", default="")
    ).strip()
    if not ingredient_name:
        raise ParseError(f"Missing ingredient_name on stock doc {fs_doc_id} line {line_no}")

    unit_code = _text(
        _pick(
            raw,
            "alapanyag_kiszereles_nev",
            "kiszerelesnev",
            "kiszereles",
            "unit_name",
            "unit_code",
            "me",
            "mertekegyseg",
        )
    )
    qty = parse_hu_decimal(_pick(raw, "mennyiseg", "qty"))
    if qty is None:
        raise ParseError(f"Missing qty on stock doc {fs_doc_id} line {line_no}")

    unit_price_net = parse_hu_decimal(
        _pick(raw, "tetelar", "unit_price_net", "netto_egysegar", "egysegar", "nettoar", "ar")
    )
    unit_price_gross = parse_hu_decimal(
        _pick(raw, "btetelar", "unit_price_gross", "brutto_egysegar", "bruttoar")
    )
    line_net = parse_hu_decimal(
        _pick(raw, "nertek", "value_net", "line_net", "osszeg", "netto", "netto_ertek")
    )
    line_gross = parse_hu_decimal(
        _pick(raw, "bertek", "value_gross", "line_gross", "osszegbrutto", "brutto", "brutto_ertek")
    )
    vat_rate = parse_hu_decimal(_pick(raw, "afa_ertek", "vat_rate", "afa", "afakulcs"))

    canonical_fields = {
        "fs_doc_id": fs_doc_id,
        "line_no": line_no,
        "fs_warehouse_id": fs_warehouse_id,
        "warehouse_name": warehouse_name,
        "ingredient_name": ingredient_name,
        "unit_code": unit_code,
        "qty": qty,
        "unit_price_net": unit_price_net,
        "unit_price_gross": unit_price_gross,
        "line_net": line_net,
        "line_gross": line_gross,
        "vat_rate": vat_rate,
    }
    return StockDocLineRecord(
        fs_doc_id=fs_doc_id,
        line_no=line_no,
        doc_date=doc_date,
        fs_warehouse_id=fs_warehouse_id,
        warehouse_name=warehouse_name,
        ingredient_name=ingredient_name,
        unit_code=unit_code,
        qty=qty,
        unit_price_net=unit_price_net,
        unit_price_gross=unit_price_gross,
        line_net=line_net,
        line_gross=line_gross,
        vat_rate=vat_rate,
        dq_flag=None,
        payload_hash=canonical_payload_hash(canonical_fields),
        raw_payload=raw,
    )


@dataclass(frozen=True, slots=True)
class WorkdayRecord:
    """Matches real `fruitsys.workdays(restaurant_id, id, opened_at, closed_at)`."""

    fs_workday_id: int
    fs_restaurant_id: int
    fs_warehouse_id: int | None
    business_date: date
    is_closed: bool
    opened_at: datetime | None
    closed_at: datetime | None
    closing_total_gross: Decimal | None
    location_name: str | None
    payload_hash: str
    raw_payload: dict[str, Any]


def parse_workday(raw: dict[str, Any], *, fs_restaurant_id: int) -> WorkdayRecord:
    """Parse a workday from either live `munkanapvalasztas_munkanapfeltolt.php` (`irany=0`)
    (`{nyitas_ido, nyitzar, munkanapid, nap}`) or standard Kendo JSON rows.
    """
    fs_workday_id = parse_int(
        _pick(raw, "fs_workday_id", "munkanapid", "id"),
        required=True,
        field_name="fs_workday_id",
    )
    fs_warehouse_id = parse_int(_pick(raw, "fs_warehouse_id", "raktarid", "raktar_id"))

    opened_at = parse_timestamp(_pick(raw, "opened_at", "nyitas_ido", "nyitas"))
    closed_at = parse_timestamp(_pick(raw, "closed_at", "zaras_ido", "zaras"))

    # Live FruitSys `nyitzar` format:
    # - open:   "2026-12-08 11:00:13" (no ' - ')
    # - closed: "2026-12-27 11:35:09 - 2026-12-27 20:13:04" (split on ' - ')
    nyitzar = raw.get("nyitzar")
    if isinstance(nyitzar, str) and nyitzar.strip():
        if " - " in nyitzar:
            left, right = nyitzar.split(" - ", 1)
            if opened_at is None:
                opened_at = parse_timestamp(left.strip())
            if closed_at is None:
                closed_at = parse_timestamp(right.strip())
        elif opened_at is None:
            opened_at = parse_timestamp(nyitzar.strip())

    bdate_raw = _pick(raw, "business_date", "munkanap", "datum", "nyitas_datum", "nyitas_ido")
    if bdate_raw is not None:
        business_date = parse_date(bdate_raw, required=True, field_name="business_date")
    elif opened_at is not None:
        business_date = opened_at.astimezone(BUDAPEST_TZ).date()
    else:
        raise ParseError(f"Missing business_date on workday {fs_workday_id}")

    is_closed = parse_bool(
        _pick(raw, "is_closed", "lezarva", "zart", "statusz_lezart"),
        default=closed_at is not None,
    )
    if is_closed and closed_at is None:
        closed_at = datetime(
            business_date.year, business_date.month, business_date.day, 23, 59, 59, tzinfo=BUDAPEST_TZ  # type: ignore[union-attr]
        )
    closing_total_gross = parse_hu_decimal(
        _pick(raw, "closing_total_gross", "forgalom_brutto", "brutto_osszeg", "osszeg")
    )
    loc_raw = _pick(raw, "location_name", "etteremnev", "raktarnev", "nev")

    return WorkdayRecord(
        fs_workday_id=fs_workday_id,  # type: ignore[arg-type]
        fs_restaurant_id=fs_restaurant_id,
        fs_warehouse_id=fs_warehouse_id,
        business_date=business_date,  # type: ignore[arg-type]
        is_closed=is_closed,
        opened_at=opened_at,
        closed_at=closed_at,
        closing_total_gross=closing_total_gross,
        location_name=_text(loc_raw),
        payload_hash=canonical_payload_hash(raw),
        raw_payload=raw,
    )


@dataclass(frozen=True, slots=True)
class ReceiptRecord:
    """Matches real `fruitsys_raw.receipts` + parsed `fruitsys.receipt_lines`."""

    fs_restaurant_id: int
    fs_receipt_id: int
    fs_workday_id: int | None
    fs_warehouse_id: int | None
    business_date: date
    datum: datetime | None  # naive Europe/Budapest timestamp (matches fruitsys_raw.receipts.datum)
    kezdoido: datetime | None  # naive Europe/Budapest timestamp
    vegosszeg: Decimal | None
    kedvezmeny: Decimal | None
    szervizdij: Decimal | None
    borravalo: Decimal | None
    koltseg: Decimal | None
    asztal: str | None
    helyszin: str | None
    vendegszam: Decimal | None
    userid: int | None
    user_nev: str | None
    felutok: str | None
    gep_id: int | None
    nktakrsz: str | None
    vip: str | None
    ugyfelid: str | None
    is_storno: bool
    lines_text: str | None
    parsed_lines: list[ReceiptLineRecord] = field(default_factory=list)
    extra: dict[str, Any] = field(default_factory=dict)
    payload_hash: str = ""
    raw_payload: dict[str, Any] = field(default_factory=dict)

    @property
    def gross_total(self) -> Decimal | None:
        return self.vegosszeg


def parse_receipt(
    raw: dict[str, Any],
    *,
    fs_restaurant_id: int,
    fs_workday_id: int | None,
    business_date: date,
    default_warehouse_id: int | None = None,
    default_storno: bool = False,
) -> ReceiptRecord:
    """Parse a receipt row from live `/raktar/szamlalista20_master.php` (preserving ALL `afa*` keys in `extra`)."""
    fs_receipt_id = parse_int(
        _pick(raw, "szamlakid", "fs_receipt_id", "szamlaid", "nyugtaid", "id"),
        required=True,
        field_name="szamlakid",
    )
    munkanapid = parse_int(_pick(raw, "munkanapid")) or fs_workday_id
    fs_warehouse_id = (
        parse_int(_pick(raw, "fs_warehouse_id", "raktarid", "raktar_id")) or default_warehouse_id
    )
    datum = parse_naive_budapest_timestamp(_pick(raw, "datum", "issued_at", "datum_ido"))
    kezdoido = parse_naive_budapest_timestamp(_pick(raw, "kezdoido"))
    r_date = datum.date() if datum is not None else (parse_date(_pick(raw, "business_date", "datum")) or business_date)

    vegosszeg = parse_hu_decimal(
        _pick(raw, "szamla_vegosszeg", "vegosszeg", "gross_total", "brutto", "brutto_osszeg", "osszeg")
    )
    kedvezmeny = parse_hu_decimal(_pick(raw, "kedvezmeny"))
    szervizdij = parse_hu_decimal(_pick(raw, "szervizdij"))
    borravalo = parse_hu_decimal(_pick(raw, "borravaloosszeg", "borravalo"))
    koltseg = parse_hu_decimal(_pick(raw, "koltseg"))

    asztal = _text(_pick(raw, "asztalnev", "asztal"))
    helyszin = _text(_pick(raw, "helyszinnev", "helyszin"))
    vendegszam = parse_hu_decimal(_pick(raw, "vendegszam"))
    userid = parse_int(_pick(raw, "userid"))
    user_nev = _text(_pick(raw, "unev", "user_nev"))
    felutok = _text(_pick(raw, "felutouserek", "felutok"))
    gep_id = parse_int(_pick(raw, "gep_id"))
    nktakrsz = _text(_pick(raw, "nktakrsz", "receipt_no", "szamlaszam"))
    vip = _text(_pick(raw, "vipcsoport", "vip"))
    ugyfelid = _text(_pick(raw, "ugyfelid"))
    is_storno = default_storno or parse_bool(_pick(raw, "is_storno", "storno", "sztorno"), default=False)

    nyomtatkep = raw.get("nyomtatkep") if "nyomtatkep" in raw else raw.get("lines")
    lines_text: str | None = nyomtatkep if isinstance(nyomtatkep, str) else None
    if lines_text is not None:
        parsed_lines = parse_receipt_lines_text(
            lines_text,
            restaurant_id=fs_restaurant_id,
            receipt_id=fs_receipt_id,  # type: ignore[arg-type]
        )
    elif isinstance(raw.get("lines") or raw.get("tetelek"), list):
        raw_line_dicts = raw.get("lines") or raw.get("tetelek") or []
        parsed_lines = parse_receipt_lines_dicts(
            raw_line_dicts,
            restaurant_id=fs_restaurant_id,
            receipt_id=fs_receipt_id,  # type: ignore[arg-type]
        )
    else:
        parsed_lines = []

    # Preserve EVERY `afa*` key (even 0) plus all other non-column metadata inside `extra` JSONB
    # so `analytics.mv_sales_daily` computes exact Nettó revenue!
    extra = {
        k: v
        for k, v in raw.items()
        if k not in _RECEIPT_TOP_LEVEL_KEYS and (k.lower().startswith("afa") or v not in (None, ""))
    }

    return ReceiptRecord(
        fs_restaurant_id=fs_restaurant_id,
        fs_receipt_id=fs_receipt_id,  # type: ignore[arg-type]
        fs_workday_id=munkanapid,
        fs_warehouse_id=fs_warehouse_id,
        business_date=r_date,
        datum=datum,
        kezdoido=kezdoido,
        vegosszeg=vegosszeg,
        kedvezmeny=kedvezmeny,
        szervizdij=szervizdij,
        borravalo=borravalo,
        koltseg=koltseg,
        asztal=asztal,
        helyszin=helyszin,
        vendegszam=vendegszam,
        userid=userid,
        user_nev=user_nev,
        felutok=felutok,
        gep_id=gep_id,
        nktakrsz=nktakrsz,
        vip=vip,
        ugyfelid=ugyfelid,
        is_storno=is_storno,
        lines_text=lines_text,
        parsed_lines=parsed_lines,
        extra=extra,
        payload_hash=canonical_payload_hash(raw),
        raw_payload=raw,
    )


@dataclass(frozen=True, slots=True)
class ProductRecord:
    """Matches real `fruitsys.products` table."""

    restaurant_id: int
    product_id: int | None
    name: str | None
    category: str | None
    vat_name: str | None
    unit: str | None
    price: Decimal | None
    inactive: bool
    barcode: str | None
    ntak_category: str | None
    has_recipe: bool


def parse_product(raw: dict[str, Any], *, fs_restaurant_id: int) -> ProductRecord:
    """Parse a row from `termek_query.php` into `ProductRecord`.

    Live FruitSys `termek_query` uses `"vanreceptura": "Igen"|"Nem"` for `has_recipe`
    and `"inaktiv": "Inaktív"|"Aktív"` for `inactive`.
    """
    return ProductRecord(
        restaurant_id=fs_restaurant_id,
        product_id=parse_int(_pick(raw, "termekid", "id")),
        name=_text(_pick(raw, "nev", "termeknev", "name")),
        category=_text(_pick(raw, "kategoria", "kategorianev", "category")),
        vat_name=_text(_pick(raw, "afanev", "vat_name")),
        unit=_text(_pick(raw, "kiszerelesnev", "me", "unit")),
        price=parse_hu_decimal(_pick(raw, "ar", "price")),
        inactive=parse_inactive_flag(_pick(raw, "inaktiv", "inactive"), default=False),
        barcode=_text(_pick(raw, "vonalkod", "barcode")),
        ntak_category=_text(_pick(raw, "ntak", "ntak_category")),
        has_recipe=parse_bool(_pick(raw, "vanreceptura", "vanrecept", "has_recipe"), default=False),
    )


@dataclass(frozen=True, slots=True)
class IngredientRecord:
    """Matches real `fruitsys.ingredients` table."""

    ingredient_id: int | None
    name: str | None
    sku: str | None
    group_name: str | None
    vat_id: int | None
    vat_name: str | None
    ingredient_type: int | None
    base_unit: str | None
    has_recipe: bool


def parse_ingredient(raw: dict[str, Any]) -> IngredientRecord:
    """Parse a row from `alapanyag_query.php` into `IngredientRecord`."""
    return IngredientRecord(
        ingredient_id=parse_int(_pick(raw, "alapanyagid", "id")),
        name=_text(_pick(raw, "nev", "alapanyagnev", "name")),
        sku=_text(_pick(raw, "cikkszam", "sku")),
        group_name=_text(_pick(raw, "csoportnev", "group_name")),
        vat_id=parse_int(_pick(raw, "afaid", "vat_id")),
        vat_name=_text(_pick(raw, "afanev", "vat_name")),
        ingredient_type=parse_int(_pick(raw, "tipus", "type")),
        base_unit=_text(_pick(raw, "kiszerelesnev", "me", "base_unit")),
        has_recipe=parse_bool(_pick(raw, "vanreceptura", "vanrecept", "has_recipe"), default=False),
    )
