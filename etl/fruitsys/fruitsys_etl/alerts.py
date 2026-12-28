"""Structured JSON alerting + optional Slack / Telegram / generic Webhook dispatch."""

from __future__ import annotations

import json
import logging
import sys
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
from typing import Any, TextIO

import httpx

logger = logging.getLogger(__name__)


@dataclass(frozen=True, slots=True)
class AlertEvent:
    """Structured alert payload emitted to stdout/journald and optional webhooks."""

    severity: str  # "P0" | "P1" | "info"
    event_type: str
    title: str
    message: str
    timestamp: str = field(default_factory=lambda: datetime.now(timezone.utc).isoformat())
    source: str = "fruitsys_etl"
    details: dict[str, Any] = field(default_factory=dict)

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)

    def to_json(self) -> str:
        return json.dumps(self.to_dict(), ensure_ascii=False, sort_keys=True)

    def to_slack_payload(self) -> dict[str, Any]:
        header = f"[{self.severity}] {self.title}"
        return {
            "text": f"{header}: {self.message}",
            "blocks": [
                {
                    "type": "header",
                    "text": {"type": "plain_text", "text": header[:150]},
                },
                {
                    "type": "section",
                    "text": {"type": "mrkdwn", "text": self.message},
                },
                {
                    "type": "context",
                    "elements": [
                        {
                            "type": "mrkdwn",
                            "text": (
                                f"event=`{self.event_type}` | source=`{self.source}` | "
                                f"ts=`{self.timestamp}`"
                            ),
                        }
                    ],
                },
            ],
        }

    def to_telegram_payload(self, chat_id: str) -> dict[str, Any]:
        text = f"[{self.severity}] {self.title}\n{self.message}\n({self.event_type})"
        return {
            "chat_id": chat_id,
            "text": text,
            "disable_web_page_preview": True,
        }


class AlertDispatcher:
    """Dispatches structured alerts to stdout (Orca/journald) and optional webhooks."""

    def __init__(
        self,
        *,
        webhook_url: str | None = None,
        slack_webhook_url: str | None = None,
        telegram_bot_token: str | None = None,
        telegram_chat_id: str | None = None,
        stream: TextIO | None = None,
        transport: httpx.BaseTransport | None = None,
        timeout: float = 10.0,
    ) -> None:
        self.webhook_url = webhook_url
        self.slack_webhook_url = slack_webhook_url
        self.telegram_bot_token = telegram_bot_token
        self.telegram_chat_id = telegram_chat_id
        self._stream = stream if stream is not None else sys.stdout
        self._transport = transport
        self._timeout = timeout
        self.emitted: list[AlertEvent] = []

    def emit(self, event: AlertEvent) -> AlertEvent:
        """Emit structured JSON alert line and fan out to any configured webhooks."""
        self.emitted.append(event)
        line = event.to_json()
        try:
            self._stream.write(line + "\n")
            self._stream.flush()
        except Exception:  # pragma: no cover - defensive stdout guard
            logger.warning("Failed writing alert JSON to stream")

        if self.webhook_url or self.slack_webhook_url or (
            self.telegram_bot_token and self.telegram_chat_id
        ):
            self._send_outbound(event)
        return event

    def _send_outbound(self, event: AlertEvent) -> None:
        with httpx.Client(timeout=self._timeout, transport=self._transport) as client:
            if self.webhook_url:
                try:
                    client.post(self.webhook_url, json=event.to_dict())
                except Exception as exc:
                    logger.error("Generic alert webhook failed: %s", exc)

            if self.slack_webhook_url:
                try:
                    client.post(self.slack_webhook_url, json=event.to_slack_payload())
                except Exception as exc:
                    logger.error("Slack alert webhook failed: %s", exc)

            if self.telegram_bot_token and self.telegram_chat_id:
                url = f"https://api.telegram.org/bot{self.telegram_bot_token}/sendMessage"
                try:
                    client.post(url, json=event.to_telegram_payload(self.telegram_chat_id))
                except Exception as exc:
                    logger.error("Telegram alert failed: %s", exc)

    def emit_auth_failure(
        self,
        *,
        message: str,
        endpoint: str,
        relogin_attempts: int,
        max_relogin_attempts: int,
    ) -> AlertEvent:
        return self.emit(
            AlertEvent(
                severity="P0",
                event_type="auth_failure",
                title="FruitSys authentication failure",
                message=message,
                details={
                    "endpoint": endpoint,
                    "relogin_attempts": relogin_attempts,
                    "max_relogin_attempts": max_relogin_attempts,
                },
            )
        )

    def emit_job_failure(
        self,
        *,
        message: str,
        run_id: str | int | None = None,
        details: dict[str, Any] | None = None,
    ) -> AlertEvent:
        merged = dict(details or {})
        if run_id is not None:
            merged["run_id"] = run_id
        return self.emit(
            AlertEvent(
                severity="P0",
                event_type="job_failure",
                title="FruitSys ETL job failure",
                message=message,
                details=merged,
            )
        )

    def emit_unclosed_workday(
        self,
        *,
        fs_restaurant_id: int,
        fs_workday_id: int,
        business_date: str,
        fs_warehouse_id: int | None = None,
        has_external_pos: bool = False,
    ) -> AlertEvent:
        """Emit unclosed workday alert; downgraded to info for has_external_pos=True sites."""
        severity = "info" if has_external_pos else "P1"
        suffix = " (external POS site; downgraded to info)" if has_external_pos else ""
        return self.emit(
            AlertEvent(
                severity=severity,
                event_type="unclosed_workday",
                title="FruitSys workday still unclosed",
                message=(
                    f"Restaurant {fs_restaurant_id} workday {fs_workday_id} ({business_date}) "
                    f"is still unclosed{suffix}"
                ),
                details={
                    "fs_restaurant_id": fs_restaurant_id,
                    "fs_workday_id": fs_workday_id,
                    "fs_warehouse_id": fs_warehouse_id,
                    "business_date": business_date,
                    "has_external_pos": has_external_pos,
                },
            )
        )

    def emit_zero_receipts(
        self,
        *,
        fs_restaurant_id: int,
        fs_workday_id: int,
        business_date: str,
        fs_warehouse_id: int | None = None,
        has_external_pos: bool = False,
    ) -> AlertEvent:
        """Emit zero-receipts alert; downgraded to info for has_external_pos=True sites."""
        severity = "info" if has_external_pos else "P1"
        suffix = " (external POS site; downgraded to info)" if has_external_pos else ""
        return self.emit(
            AlertEvent(
                severity=severity,
                event_type="zero_receipts",
                title="Zero POS receipts synced for workday",
                message=(
                    f"Restaurant {fs_restaurant_id} workday {fs_workday_id} ({business_date}) "
                    f"returned 0 POS receipts{suffix}"
                ),
                details={
                    "fs_restaurant_id": fs_restaurant_id,
                    "fs_workday_id": fs_workday_id,
                    "fs_warehouse_id": fs_warehouse_id,
                    "business_date": business_date,
                    "has_external_pos": has_external_pos,
                },
            )
        )

    def emit_consumption_variance(
        self,
        *,
        message: str,
        fs_warehouse_id: int,
        has_external_pos: bool = False,
        details: dict[str, Any] | None = None,
    ) -> AlertEvent:
        """Emit consumption variance alert; downgraded to info for has_external_pos=True sites."""
        severity = "info" if has_external_pos else "P1"
        merged = dict(details or {})
        merged["fs_warehouse_id"] = fs_warehouse_id
        merged["has_external_pos"] = has_external_pos
        return self.emit(
            AlertEvent(
                severity=severity,
                event_type="consumption_variance",
                title="FruitSys consumption variance",
                message=message,
                details=merged,
            )
        )

    def emit_receipt_total_deviation(
        self,
        *,
        message: str,
        has_external_pos: bool = False,
        details: dict[str, Any] | None = None,
    ) -> AlertEvent:
        severity = "info" if has_external_pos else "P0"
        merged = dict(details or {})
        merged["has_external_pos"] = has_external_pos
        return self.emit(
            AlertEvent(
                severity=severity,
                event_type="receipt_total_deviation",
                title="POS receipt total deviation > 2%",
                message=message,
                details=merged,
            )
        )

    def emit_dq_p0_anomaly(
        self,
        *,
        code: str,
        entity_name: str,
        external_id: str,
        message: str,
        details: dict[str, Any] | None = None,
    ) -> AlertEvent:
        merged = dict(details or {})
        merged.update({"code": code, "entity_name": entity_name, "external_id": external_id})
        return self.emit(
            AlertEvent(
                severity="P0",
                event_type="dq_p0_anomaly",
                title=f"FruitSys P0 DQ anomaly: {code}",
                message=message,
                details=merged,
            )
        )
