"""Data Quality (DQ) anomaly detection rules for FruitSys ETL."""

from __future__ import annotations

from dataclasses import dataclass, field
from decimal import Decimal
from typing import Any

from fruitsys_etl.parsers import DailyStockSnapshotRecord, StockDocLineRecord

SMALL_UNITS = frozenset({"g", "gr", "gramm", "ml"})
BULK_UNITS = frozenset({"kg", "l", "liter", "lt"})

MAX_SMALL_UNIT_PRICE_HUF = Decimal("50")
MAX_SINGLE_ITEM_STOCK_VALUE_HUF = Decimal("2000000")
MAX_BULK_QTY_KG_L = Decimal("500")
EXTREME_NEGATIVE_STOCK_QTY = Decimal("-100")
DEFAULT_RECEIPT_DEVIATION_RATIO = Decimal("0.02")
DEFAULT_CONSUMPTION_VARIANCE_RATIO = Decimal("0.20")


@dataclass(frozen=True, slots=True)
class DQIssue:
    """Represents a structured Data Quality anomaly."""

    severity: str  # "P0" | "P1" | "info"
    code: str
    entity_name: str
    external_id: str
    message: str
    fs_warehouse_id: int | None = None
    details: dict[str, Any] = field(default_factory=dict)


def format_dq_flag(issues: list[DQIssue]) -> str | None:
    """Compact deterministic dq_flag string stored alongside snapshot/doc line rows."""
    if not issues:
        return None
    tags = sorted({f"{issue.severity}:{issue.code}" for issue in issues})
    return ";".join(tags)


def check_stock_doc_line(line: StockDocLineRecord) -> list[DQIssue]:
    """Evaluate P0/P1 DQ rules on a stock document line."""
    issues: list[DQIssue] = []
    unit = (line.unit_code or "").strip().lower()
    ext_id = f"{line.fs_doc_id}:{line.line_no}"

    if unit in SMALL_UNITS and line.unit_price_net is not None:
        if line.unit_price_net > MAX_SMALL_UNIT_PRICE_HUF:
            issues.append(
                DQIssue(
                    severity="P0",
                    code="UNIT_PRICE_ANOMALY_G_ML",
                    entity_name="fruitsys.stock_doc_lines",
                    external_id=ext_id,
                    fs_warehouse_id=line.fs_warehouse_id,
                    message=(
                        f"Unit price {line.unit_price_net} Ft/{unit} exceeds "
                        f"{MAX_SMALL_UNIT_PRICE_HUF} Ft threshold for '{line.ingredient_name}'"
                    ),
                    details={
                        "fs_doc_id": line.fs_doc_id,
                        "line_no": line.line_no,
                        "unit_code": unit,
                        "unit_price_net": str(line.unit_price_net),
                    },
                )
            )

    if unit in BULK_UNITS and abs(line.qty) > MAX_BULK_QTY_KG_L:
        issues.append(
            DQIssue(
                severity="P1",
                code="QTY_EXTREME_KG_L",
                entity_name="fruitsys.stock_doc_lines",
                external_id=ext_id,
                fs_warehouse_id=line.fs_warehouse_id,
                message=(
                    f"Line qty {line.qty} {unit} exceeds {MAX_BULK_QTY_KG_L} {unit} "
                    f"for '{line.ingredient_name}'"
                ),
                details={
                    "fs_doc_id": line.fs_doc_id,
                    "line_no": line.line_no,
                    "unit_code": unit,
                    "qty": str(line.qty),
                },
            )
        )

    return issues


def check_daily_stock_snapshot(snap: DailyStockSnapshotRecord) -> list[DQIssue]:
    """Evaluate P0/P1 DQ rules on a daily stock snapshot row."""
    issues: list[DQIssue] = []
    unit = (snap.unit_code or "").strip().lower()
    ext_id = f"{snap.snapshot_date.isoformat()}:{snap.fs_warehouse_id}:{snap.fs_ingredient_id}"

    if unit in SMALL_UNITS:
        for label, cost in (
            ("avg_unit_cost", snap.avg_unit_cost),
            ("fifo_unit_cost", snap.fifo_unit_cost),
            ("last_unit_cost", snap.last_unit_cost),
        ):
            if cost is not None and cost > MAX_SMALL_UNIT_PRICE_HUF:
                issues.append(
                    DQIssue(
                        severity="P0",
                        code="UNIT_PRICE_ANOMALY_G_ML",
                        entity_name="fruitsys.stock_levels",
                        external_id=ext_id,
                        fs_warehouse_id=snap.fs_warehouse_id,
                        message=(
                            f"Snapshot {label}={cost} Ft/{unit} exceeds "
                            f"{MAX_SMALL_UNIT_PRICE_HUF} Ft threshold"
                        ),
                        details={
                            "fs_warehouse_id": snap.fs_warehouse_id,
                            "fs_ingredient_id": snap.fs_ingredient_id,
                            "unit_code": unit,
                            label: str(cost),
                        },
                    )
                )
                break

    if snap.book_value_net is not None and snap.book_value_net > MAX_SINGLE_ITEM_STOCK_VALUE_HUF:
        issues.append(
            DQIssue(
                severity="P0",
                code="STOCK_VALUE_EXTREME",
                entity_name="fruitsys.stock_levels",
                external_id=ext_id,
                fs_warehouse_id=snap.fs_warehouse_id,
                message=(
                    f"Single-item stock value {snap.book_value_net} Ft exceeds "
                    f"{MAX_SINGLE_ITEM_STOCK_VALUE_HUF} Ft threshold"
                ),
                details={
                    "fs_warehouse_id": snap.fs_warehouse_id,
                    "fs_ingredient_id": snap.fs_ingredient_id,
                    "book_value_net": str(snap.book_value_net),
                },
            )
        )

    if unit in BULK_UNITS and abs(snap.book_qty) > MAX_BULK_QTY_KG_L:
        issues.append(
            DQIssue(
                severity="P1",
                code="QTY_EXTREME_KG_L",
                entity_name="fruitsys.stock_levels",
                external_id=ext_id,
                fs_warehouse_id=snap.fs_warehouse_id,
                message=(
                    f"Snapshot book_qty {snap.book_qty} {unit} exceeds "
                    f"{MAX_BULK_QTY_KG_L} {unit}"
                ),
                details={
                    "fs_warehouse_id": snap.fs_warehouse_id,
                    "fs_ingredient_id": snap.fs_ingredient_id,
                    "unit_code": unit,
                    "book_qty": str(snap.book_qty),
                },
            )
        )

    if snap.book_qty < EXTREME_NEGATIVE_STOCK_QTY:
        issues.append(
            DQIssue(
                severity="P1",
                code="NEGATIVE_STOCK_EXTREME",
                entity_name="fruitsys.stock_levels",
                external_id=ext_id,
                fs_warehouse_id=snap.fs_warehouse_id,
                message=(
                    f"Extreme negative stock book_qty={snap.book_qty} "
                    f"(< {EXTREME_NEGATIVE_STOCK_QTY})"
                ),
                details={
                    "fs_warehouse_id": snap.fs_warehouse_id,
                    "fs_ingredient_id": snap.fs_ingredient_id,
                    "book_qty": str(snap.book_qty),
                },
            )
        )

    return issues


def check_receipt_total_deviation(
    *,
    receipt_total: Decimal,
    closing_total: Decimal,
    fs_restaurant_id: int,
    fs_workday_id: int,
    fs_warehouse_id: int | None = None,
    has_external_pos: bool = False,
    threshold_ratio: Decimal = DEFAULT_RECEIPT_DEVIATION_RATIO,
) -> DQIssue | None:
    """Check if POS receipt sum deviates from daily closing total by > 2%.

    For locations with has_external_pos=True (e.g., Time Out Market, raktarid=11),
    severity is always downgraded to `info` (never P0/P1).
    """
    if receipt_total == 0 and closing_total == 0:
        return None
    denom = max(abs(closing_total), Decimal("1"))
    deviation = abs(receipt_total - closing_total) / denom
    if deviation <= threshold_ratio:
        return None

    severity = "info" if has_external_pos else "P0"
    pct = (deviation * Decimal("100")).quantize(Decimal("0.01"))
    return DQIssue(
        severity=severity,
        code="RECEIPT_TOTAL_DEVIATION",
        entity_name="fruitsys_raw.receipts",
        external_id=f"{fs_restaurant_id}:{fs_workday_id}",
        fs_warehouse_id=fs_warehouse_id,
        message=(
            f"Receipt total ({receipt_total} Ft) deviates from workday closing total "
            f"({closing_total} Ft) by {pct}%"
        ),
        details={
            "fs_restaurant_id": fs_restaurant_id,
            "fs_workday_id": fs_workday_id,
            "fs_warehouse_id": fs_warehouse_id,
            "receipt_total": str(receipt_total),
            "closing_total": str(closing_total),
            "deviation_pct": str(pct),
            "has_external_pos": has_external_pos,
        },
    )


def check_consumption_variance(
    *,
    theoretical_qty: Decimal,
    actual_qty: Decimal,
    fs_warehouse_id: int,
    external_id: str,
    has_external_pos: bool = False,
    threshold_ratio: Decimal = DEFAULT_CONSUMPTION_VARIANCE_RATIO,
) -> DQIssue | None:
    """Check consumption variance between theoretical POS usage and actual stock usage.

    For locations with has_external_pos=True (e.g., Time Out Market, raktarid=11),
    severity is always downgraded to `info` (never P0/P1).
    """
    if theoretical_qty == 0 and actual_qty == 0:
        return None
    denom = max(abs(actual_qty), Decimal("1"))
    variance = abs(actual_qty - theoretical_qty) / denom
    if variance <= threshold_ratio:
        return None

    severity = "info" if has_external_pos else "P1"
    pct = (variance * Decimal("100")).quantize(Decimal("0.01"))
    return DQIssue(
        severity=severity,
        code="CONSUMPTION_VARIANCE",
        entity_name="fruitsys.stock_levels",
        external_id=external_id,
        fs_warehouse_id=fs_warehouse_id,
        message=(
            f"Consumption variance {pct}% (theoretical={theoretical_qty}, actual={actual_qty})"
        ),
        details={
            "fs_warehouse_id": fs_warehouse_id,
            "theoretical_qty": str(theoretical_qty),
            "actual_qty": str(actual_qty),
            "variance_pct": str(pct),
            "has_external_pos": has_external_pos,
        },
    )
