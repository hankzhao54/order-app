"""Tests for Hungarian decimals, Kendo HTML dataSource.data, keszlet.php griddata, var honapok, and nyomtatkep."""

from __future__ import annotations

from datetime import date, datetime
from decimal import Decimal

import pytest

from fruitsys_etl.exceptions import LoginRequiredError, ParseError
from fruitsys_etl.parsers import (
    canonical_payload_hash,
    extract_honapok_workdays,
    extract_kendo_datasource_data,
    extract_keszlet_griddata,
    parse_bool,
    parse_daily_stock_snapshot,
    parse_date,
    parse_hu_decimal,
    parse_inactive_flag,
    parse_ingredient,
    parse_product,
    parse_receipt,
    parse_stock_doc_header,
    parse_stock_doc_line,
    parse_workday,
    terminal_prefix_of,
)
from tests.fixtures import (
    KESZLET_HTML_SAMPLE,
    LOGIN_HTML_2476,
    RAKTARAK_KENDO_HTML,
    REAL_SAMPLE_RECEIPT_DINEIN,
    REAL_SAMPLE_RECEIPT_WOLT,
    SZAMLALISTA20_HONAPOK_HTML,
)


@pytest.mark.parametrize(
    ("raw", "expected"),
    [
        ("1,50", Decimal("1.50")),
        ("1 234,56", Decimal("1234.56")),
        ("1\u00a0234,56 Ft", Decimal("1234.56")),
        ("1.234,56", Decimal("1234.56")),
        ("1,234.56", Decimal("1234.56")),
        ("-120,25", Decimal("-120.25")),
        ("1,5e-3", Decimal("0.0015")),
        ("2.5E+2", Decimal("250")),
        (42, Decimal("42")),
        (3.14, Decimal("3.14")),
        ("", None),
        ("  ", None),
        ("-", None),
        (None, None),
    ],
)
def test_parse_hu_decimal(raw: object, expected: Decimal | None) -> None:
    assert parse_hu_decimal(raw) == expected


def test_parse_hu_decimal_rejects_garbage() -> None:
    with pytest.raises(ParseError):
        parse_hu_decimal("nem_szam")


def test_parse_date_formats() -> None:
    assert parse_date("2026-12-26") == date(2026, 12, 26)
    assert parse_date("2026.12.26.") == date(2026, 12, 26)
    assert parse_date("2026-12-26 04:30:00") == date(2026, 12, 26)
    assert parse_date("/Date(1798243200000)/") == date(2026, 12, 26)


def test_extract_kendo_datasource_data_html_json_and_login_guard() -> None:
    rows = extract_kendo_datasource_data(RAKTARAK_KENDO_HTML)
    assert len(rows) == 5
    assert rows[0]["raktarid"] == 2
    assert rows[0]["raktarnev"] == "Bistro Raktár"
    assert rows[4]["raktarid"] == 11
    assert rows[4]["raktarnev"] == "Time Out Market"

    # Raw JSON fallback
    assert extract_kendo_datasource_data('[{"id": 1, "nev": "A"}]') == [{"id": 1, "nev": "A"}]
    assert extract_kendo_datasource_data('{"data": [{"id": 2}]}') == [{"id": 2}]

    # var griddata fallback
    grid_rows = extract_kendo_datasource_data(KESZLET_HTML_SAMPLE)
    assert len(grid_rows) == 5

    # Login form guard
    with pytest.raises(LoginRequiredError):
        extract_kendo_datasource_data(LOGIN_HTML_2476)


def test_extract_keszlet_griddata_live_keys_and_hu_decimals() -> None:
    rows = extract_keszlet_griddata(KESZLET_HTML_SAMPLE)
    assert len(rows) == 5
    assert rows[0]["alapanyagnev"] == "Ramen tészta [friss]; 160g/adag"
    assert rows[1]["raktarid"] == 11
    assert rows[2]["alapanyagnev"] == 'Sáfrány [teszt "idézőjel"]'

    snap0 = parse_daily_stock_snapshot(rows[0], snapshot_date=date(2026, 12, 26))
    assert snap0.fs_warehouse_id == 2
    assert snap0.fs_ingredient_id == 101
    assert snap0.ingredient_name == "Ramen tészta [friss]; 160g/adag"
    assert snap0.group_name == "Tészták"
    assert snap0.unit_code == "kg"
    assert snap0.book_qty == Decimal("24.50")
    assert snap0.fifo_unit_cost == Decimal("1250.00")
    assert snap0.avg_unit_cost == Decimal("1200.50")
    assert snap0.last_unit_cost == Decimal("1300.00")
    assert snap0.book_value_net == Decimal("29412.25")
    assert snap0.vat_rate == Decimal("27")

    snap_tom = parse_daily_stock_snapshot(rows[1], snapshot_date=date(2026, 12, 26))
    assert snap_tom.fs_warehouse_id == 11
    assert snap_tom.book_qty == Decimal("18.00")
    assert snap_tom.book_value_net == Decimal("42300.00")


def test_extract_keszlet_griddata_login_html_guard() -> None:
    with pytest.raises(LoginRequiredError):
        extract_keszlet_griddata(LOGIN_HTML_2476)


def test_extract_keszlet_griddata_missing_or_unterminated_raises() -> None:
    with pytest.raises(ParseError, match="Could not locate"):
        extract_keszlet_griddata("<html><body>No script here</body></html>")
    with pytest.raises(ParseError, match="Unterminated"):
        extract_keszlet_griddata("<script>var griddata = [{'a': 1;</script>")


def test_extract_honapok_and_parse_real_nyitzar_open_vs_closed() -> None:
    honapok = extract_honapok_workdays(SZAMLALISTA20_HONAPOK_HTML)
    assert set(honapok.keys()) == {1, 2}
    wds_r1 = [parse_workday(item, fs_restaurant_id=1) for item in honapok[1]["munkanapok"]]
    assert len(wds_r1) == 3

    assert wds_r1[0].fs_workday_id == 100002280
    assert wds_r1[0].business_date == date(2026, 12, 8)
    assert wds_r1[0].is_closed is False
    assert wds_r1[0].closed_at is None

    assert wds_r1[1].fs_workday_id == 100002278
    assert wds_r1[1].business_date == date(2026, 12, 7)
    assert wds_r1[1].is_closed is True
    assert wds_r1[1].closed_at is not None
    assert wds_r1[1].closed_at.hour == 22


def test_parse_real_sample_szamla_preserves_afa_keys_and_parses_nyomtatkep() -> None:
    rec = parse_receipt(
        REAL_SAMPLE_RECEIPT_WOLT,
        fs_restaurant_id=1,
        fs_workday_id=100002278,
        business_date=date(2026, 12, 7),
    )
    assert rec.fs_receipt_id == 100093025
    assert rec.datum == datetime(2026, 12, 7, 21, 43, 50)
    assert rec.kezdoido == datetime(2026, 12, 7, 21, 2, 14)
    assert rec.vegosszeg == Decimal("18539")
    assert rec.kedvezmeny == Decimal("1501")
    assert rec.asztal == "Házhozszállítás - Wolt"
    assert rec.helyszin == "Házhozszállítás"
    assert rec.nktakrsz == "07C9001100093025"
    # CRITICAL for analytics.mv_sales_daily Nettó revenue!
    assert rec.extra["afa1_1_27"] == 13934
    assert rec.extra["afa5_1_27"] == 4605

    # default_storno=True sets is_storno even when row omits storno flag
    storno_rec = parse_receipt(
        REAL_SAMPLE_RECEIPT_WOLT,
        fs_restaurant_id=1,
        fs_workday_id=100002278,
        business_date=date(2026, 12, 7),
        default_storno=True,
    )
    assert storno_rec.is_storno is True

    lines = rec.parsed_lines
    assert len(lines) == 7
    assert lines[0].line_no == 1 and not lines[0].is_sub and lines[0].unit_price == Decimal("7530")
    assert lines[1].line_no == 2 and lines[1].is_sub and lines[1].menu_ref == 1 and lines[1].item == "Sprite (990)"
    assert lines[4].line_no == 5 and lines[4].is_sub and lines[4].menu_ref == 4 and lines[4].item == "Coca Cola (990)"
    assert lines[6].line_no == 7 and lines[6].qty is None and lines[6].unit_price == Decimal("-1501")

    rec2 = parse_receipt(
        REAL_SAMPLE_RECEIPT_DINEIN,
        fs_restaurant_id=1,
        fs_workday_id=100002278,
        business_date=date(2026, 12, 7),
    )
    assert rec2.borravalo == Decimal("718")
    assert rec2.extra["afa1_1_5"] == 11870
    assert rec2.extra["afa2_1_27"] == 2480
    assert len(rec2.parsed_lines) == 6


def test_parse_stock_doc_header_supports_real_tranzakciolistaid() -> None:
    header = parse_stock_doc_header(
        {
            "tranzakciolistaid": "10782",
            "tranzakciotipus": "bevetelezes",
            "datum": "2026-12-03 10:07:51",
            "partnerid": "44",
            "partnernev": "Metro Kft.",
            "raktarid": "7",
            "netto": "120 000,00",
            "brutto": "152 400,00",
            "szamlaszam": "INV-2026-99",
            "lezarva": "1",
        }
    )
    assert header.fs_doc_id == 10782
    assert header.doc_type == "bevetelezes"
    assert header.doc_date == date(2026, 12, 3)
    assert header.supplier_name == "Metro Kft."
    assert header.to_warehouse_id == 7
    assert header.closed is True


def test_parse_stock_doc_line_exact_live_tranzakcio_tetel_keys() -> None:
    """Regression test for Bug 2: exact live tranzakcio_tetel.php wire keys."""
    raw = {
        "bertek": 1536.7,
        "nertek": 1210,
        "afa_nev": "Etel",
        "tetelar": "6.05",
        "btetelar": 7.6835,
        "raktarid": "7",
        "afa_ertek": "27",
        "mennyiseg": 200,
        "raktarnev": "TiKk Raktár",
        "alapanyag_neve": "Pecorino",
        "tranzakciolista_id": "10065",
        "alapanyag_kiszereles_nev": "g",
    }
    line = parse_stock_doc_line(
        raw,
        fs_doc_id=10065,
        default_line_no=1,
        default_doc_date=date(2026, 12, 20),
        default_warehouse_id=None,
    )
    assert line.fs_doc_id == 10065
    assert line.line_no == 1
    assert line.ingredient_name == "Pecorino"
    assert line.unit_code == "g"
    assert line.qty == Decimal("200")
    assert line.unit_price_net == Decimal("6.05")
    assert line.unit_price_gross == Decimal("7.6835")
    assert line.line_net == Decimal("1210")
    assert line.line_gross == Decimal("1536.7")
    assert line.vat_rate == Decimal("27")
    assert line.fs_warehouse_id == 7
    assert line.warehouse_name == "TiKk Raktár"


def test_hungarian_boolean_parsing_for_products_has_recipe_and_inactive() -> None:
    """Verify Hungarian boolean parsing:
    - vanreceptura: 'Igen' -> True, 'Nem' -> False, ' igen ' -> True
    - inaktiv: 'Inaktív' -> inactive=True, 'Aktív' -> inactive=False
    - parse_ingredient also honors vanreceptura
    """
    assert parse_bool("Igen") is True
    assert parse_bool(" igen ") is True
    assert parse_bool("Nem") is False
    assert parse_bool(" NEM ") is False
    assert parse_bool("Aktív") is True
    assert parse_bool("t") is True
    assert parse_bool("f") is False
    assert parse_bool("", default=False) is False
    assert parse_bool(None, default=False) is False

    assert parse_inactive_flag("Inaktív") is True
    assert parse_inactive_flag("inaktiv") is True
    assert parse_inactive_flag("Aktív") is False
    assert parse_inactive_flag("aktiv") is False
    assert parse_inactive_flag("1") is True
    assert parse_inactive_flag("0") is False

    prod_yes = parse_product(
        {
            "termekid": "501",
            "nev": "Tonkotsu Ramen",
            "kategoria": "Ramen",
            "afanev": "27%",
            "kiszerelesnev": "db",
            "ar": "4 290,00",
            "inaktiv": "Aktív",
            "vanreceptura": "Igen",
        },
        fs_restaurant_id=1,
    )
    assert prod_yes.has_recipe is True
    assert prod_yes.inactive is False
    assert prod_yes.price == Decimal("4290.00")

    prod_no = parse_product(
        {
            "termekid": "502",
            "nev": "Régi Cola",
            "inaktiv": "Inaktív",
            "vanreceptura": "Nem",
        },
        fs_restaurant_id=1,
    )
    assert prod_no.has_recipe is False
    assert prod_no.inactive is True

    prod_mixed = parse_product(
        {
            "termekid": "503",
            "nev": "Gyoza",
            "vanreceptura": " igen ",
        },
        fs_restaurant_id=2,
    )
    assert prod_mixed.has_recipe is True
    assert prod_mixed.inactive is False

    ing_yes = parse_ingredient({"alapanyagid": "88", "nev": "Chili olaj", "vanreceptura": "Igen"})
    ing_no = parse_ingredient({"alapanyagid": "89", "nev": "Só", "vanreceptura": "Nem"})
    assert ing_yes.has_recipe is True
    assert ing_no.has_recipe is False


def test_terminal_prefix_of_and_canonical_hash() -> None:
    assert terminal_prefix_of(100093038) == "1"
    assert terminal_prefix_of(200000013) == "2"
    assert terminal_prefix_of(400019254) == "4"
    assert terminal_prefix_of(900000003) == "9"
    assert terminal_prefix_of(9001) == "0"

    h1 = canonical_payload_hash({"b": Decimal("1.50"), "a": "árvíztűrő", "d": date(2026, 12, 26)})
    h2 = canonical_payload_hash({"a": "árvíztűrő", "d": "2026-12-26", "b": Decimal("1.5")})
    assert h1 == h2
    assert len(h1) == 64
