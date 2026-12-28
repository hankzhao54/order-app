"""Tests for Hungarian decimals, keszlet.php griddata, var honapok, nyomtatkep receipt lines, and hashes."""

from __future__ import annotations

from datetime import date, datetime
from decimal import Decimal

import pytest

from fruitsys_etl.exceptions import LoginRequiredError, ParseError
from fruitsys_etl.parsers import (
    canonical_payload_hash,
    extract_honapok_workdays,
    extract_keszlet_griddata,
    parse_daily_stock_snapshot,
    parse_date,
    parse_hu_decimal,
    parse_receipt,
    parse_receipt_lines_text,
    parse_stock_doc_header,
    parse_workday,
    terminal_prefix_of,
)
from tests.fixtures import (
    KESZLET_HTML_SAMPLE,
    LOGIN_HTML_2476,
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


def test_extract_keszlet_griddata_handles_nested_brackets_quotes_and_hu_decimals() -> None:
    rows = extract_keszlet_griddata(KESZLET_HTML_SAMPLE)
    assert len(rows) == 5
    assert rows[0]["alapanyagnev"] == "Ramen tészta [friss]; 160g/adag"
    assert rows[1]["raktarid"] == 11
    assert rows[2]["alapanyagnev"] == 'Sáfrány [teszt "idézőjel"]'

    snap0 = parse_daily_stock_snapshot(rows[0], snapshot_date=date(2026, 12, 26))
    assert snap0.fs_warehouse_id == 2
    assert snap0.ingredient_name == "Ramen tészta [friss]; 160g/adag"
    assert snap0.group_name == "Tészták"
    assert snap0.book_qty == Decimal("24.50")
    assert snap0.fifo_unit_cost == Decimal("1250.00")
    assert snap0.avg_unit_cost == Decimal("1200.50")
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

    # 2026-12-08 has no " - " in nyitzar -> still OPEN!
    assert wds_r1[0].fs_workday_id == 100002280
    assert wds_r1[0].business_date == date(2026, 12, 8)
    assert wds_r1[0].is_closed is False
    assert wds_r1[0].opened_at is not None
    assert wds_r1[0].closed_at is None

    # 2026-12-07 has "2026-12-07 11:09:54 - 2026-12-07 22:00:41" -> CLOSED!
    assert wds_r1[1].fs_workday_id == 100002278
    assert wds_r1[1].business_date == date(2026, 12, 7)
    assert wds_r1[1].is_closed is True
    assert wds_r1[1].opened_at is not None
    assert wds_r1[1].closed_at is not None
    assert wds_r1[1].closed_at.hour == 22


def test_parse_real_sample_szamla_and_nyomtatkep_lines_with_subitems_and_discount() -> None:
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
    # VAT breakdown preserved in `extra` JSONB
    assert rec.extra["afa1_1_27"] == 13934
    assert rec.extra["afa5_1_27"] == 4605

    # Verify nyomtatkep parser output for fruitsys.receipt_lines
    lines = rec.parsed_lines
    assert len(lines) == 7
    # Line 1: parent menu item
    assert lines[0].line_no == 1
    assert lines[0].is_sub is False
    assert lines[0].menu_ref is None
    assert lines[0].qty == Decimal("1")
    assert lines[0].pct == Decimal("100")
    assert lines[0].unit_price == Decimal("7530")
    assert lines[0].item == "Delivery Vörös Leves  adag"
    # Line 2: sub-item under line 1
    assert lines[1].line_no == 2
    assert lines[1].is_sub is True
    assert lines[1].menu_ref == 1
    assert lines[1].unit_price is None
    assert lines[1].item == "Sprite (990)"
    # Line 5: sub-item under line 4
    assert lines[4].line_no == 5
    assert lines[4].is_sub is True
    assert lines[4].menu_ref == 4
    assert lines[4].item == "Coca Cola (990)"
    # Line 7: discount with qty=None and negative unit_price
    assert lines[6].line_no == 7
    assert lines[6].is_sub is False
    assert lines[6].qty is None
    assert lines[6].unit_price == Decimal("-1501")
    assert lines[6].item == "Discount"

    # Dine-in sample check
    rec2 = parse_receipt(
        REAL_SAMPLE_RECEIPT_DINEIN,
        fs_restaurant_id=1,
        fs_workday_id=100002278,
        business_date=date(2026, 12, 7),
    )
    assert rec2.borravalo == Decimal("718")
    assert rec2.asztal == "R42"
    assert rec2.extra["afa1_1_5"] == 11870
    assert rec2.extra["afa2_1_27"] == 2480
    assert len(rec2.parsed_lines) == 6
    assert all(not ln.is_sub for ln in rec2.parsed_lines)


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
