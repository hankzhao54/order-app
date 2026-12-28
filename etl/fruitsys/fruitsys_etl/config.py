"""Configuration and core warehouse metadata for FruitSys ETL (order-app-db)."""

from __future__ import annotations

import os
from dataclasses import dataclass, field
from pathlib import Path
from zoneinfo import ZoneInfo


@dataclass(frozen=True, slots=True)
class WarehouseConfig:
    """Metadata for a FruitSys warehouse/display location."""

    fs_warehouse_id: int
    name: str
    is_core_display: bool = True
    has_external_pos: bool = False
    fs_restaurant_id: int | None = None


# Real FruitSys restaurants (etterem 1..4) in order-app-db `fruitsys.restaurants`
DEFAULT_RESTAURANTS: dict[int, str] = {
    1: "101tigris",
    2: "101express",
    3: "101Bistro",
    4: "101bao",
}

# Core display warehouses (matches sync_ops.map_locations: Bistro=2, Tigris=3, Neo=5, TiKk=7, Time Out Market=11)
DEFAULT_CORE_WAREHOUSES: dict[int, WarehouseConfig] = {
    2: WarehouseConfig(
        fs_warehouse_id=2,
        name="Bistro",
        is_core_display=True,
        has_external_pos=False,
        fs_restaurant_id=3,
    ),
    3: WarehouseConfig(
        fs_warehouse_id=3,
        name="Tigris",
        is_core_display=True,
        has_external_pos=False,
        fs_restaurant_id=1,
    ),
    5: WarehouseConfig(
        fs_warehouse_id=5,
        name="Neo",
        is_core_display=True,
        has_external_pos=False,
        fs_restaurant_id=2,
    ),
    7: WarehouseConfig(
        fs_warehouse_id=7,
        name="Central Kitchen / TiKk",
        is_core_display=True,
        has_external_pos=False,
    ),
    11: WarehouseConfig(
        fs_warehouse_id=11,
        name="Time Out Market",
        is_core_display=True,
        has_external_pos=True,
    ),
}

DEFAULT_ALL_WAREHOUSE_IDS: tuple[int, ...] = (2, 3, 4, 5, 6, 7, 8, 9, 10, 11)


def _parse_int_tuple(raw: str | None, default: tuple[int, ...]) -> tuple[int, ...]:
    if not raw or not raw.strip():
        return default
    values: list[int] = []
    for part in raw.split(","):
        item = part.strip()
        if item:
            values.append(int(item))
    return tuple(values)


def _parse_bool(raw: str | None, default: bool = False) -> bool:
    if raw is None:
        return default
    return raw.strip().lower() in {"1", "true", "yes", "on"}


def _load_dotenv(env_file: str | Path | None) -> dict[str, str]:
    """Minimal dependency-free .env file reader."""
    if not env_file:
        return {}
    path = Path(env_file)
    if not path.is_file():
        return {}
    parsed: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or "=" not in stripped:
            continue
        key, value = stripped.split("=", 1)
        key = key.strip()
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in {'"', "'"}:
            value = value[1:-1]
        parsed[key] = value
    return parsed


@dataclass(slots=True)
class Settings:
    """Runtime configuration loaded from environment variables (and optional .env)."""

    base_url: str = "https://cloud.fruitsys.hu"
    username: str = ""
    password: str = ""
    remember_me: bool = True
    database_url: str = ""
    timezone: str = "Europe/Budapest"

    restaurant_ids: tuple[int, ...] = (1, 2, 3, 4)
    core_warehouses: dict[int, WarehouseConfig] = field(
        default_factory=lambda: dict(DEFAULT_CORE_WAREHOUSES)
    )
    snapshot_warehouse_ids: tuple[int, ...] = DEFAULT_ALL_WAREHOUSE_IDS
    external_pos_restaurant_ids: frozenset[int] = field(default_factory=frozenset)

    lookback_days: int = 3
    stock_doc_lookback_days: int = 110
    http_timeout_seconds: float = 30.0
    rate_limit_min_ms: int = 250
    rate_limit_max_ms: int = 500
    max_relogin_attempts: int = 2
    backoff_schedule_seconds: tuple[float, ...] = (2.0, 6.0, 15.0)

    endpoints_override_json: str | None = None
    endpoints_override_file: str | None = None
    analytics_refresh_sql: str | None = None

    alert_webhook_url: str | None = None
    alert_slack_webhook_url: str | None = None
    telegram_bot_token: str | None = None
    telegram_chat_id: str | None = None

    @property
    def tzinfo(self) -> ZoneInfo:
        return ZoneInfo(self.timezone)

    def has_external_pos(
        self,
        *,
        fs_warehouse_id: int | None = None,
        fs_restaurant_id: int | None = None,
        location_name: str | None = None,
    ) -> bool:
        """Return True if the location uses an external POS (e.g., Time Out Market, raktarid=11)."""
        if fs_warehouse_id is not None:
            wh = self.core_warehouses.get(fs_warehouse_id)
            if wh is not None and wh.has_external_pos:
                return True
        if fs_restaurant_id is not None:
            if fs_restaurant_id in self.external_pos_restaurant_ids:
                return True
            for wh in self.core_warehouses.values():
                if wh.fs_restaurant_id == fs_restaurant_id and wh.has_external_pos:
                    return True
        if location_name and "time out market" in location_name.strip().lower():
            return True
        return False

    @classmethod
    def from_env(
        cls,
        env_file: str | Path | None = None,
        environ: dict[str, str] | None = None,
    ) -> Settings:
        """Build Settings from OS environment overlaid on .env (auto-loaded from --env-file,
        FRUITSYS_ENV_FILE, or ./.env in CWD when environ is not explicitly passed).
        """
        source_env = environ if environ is not None else dict(os.environ)
        resolved_env_file = env_file
        if resolved_env_file is None and environ is None:
            env_hint = source_env.get("FRUITSYS_ENV_FILE")
            if env_hint:
                resolved_env_file = env_hint
            else:
                cwd_dotenv = Path.cwd() / ".env"
                if cwd_dotenv.is_file():
                    resolved_env_file = cwd_dotenv

        merged = _load_dotenv(resolved_env_file)
        # Non-empty OS env vars override .env file values
        for k, v in source_env.items():
            if v != "" or k not in merged:
                merged[k] = v

        core_warehouses = dict(DEFAULT_CORE_WAREHOUSES)
        configured_core_ids = _parse_int_tuple(
            merged.get("FRUITSYS_CORE_WAREHOUSE_IDS"),
            tuple(DEFAULT_CORE_WAREHOUSES.keys()),
        )
        external_pos_wh_ids = set(
            _parse_int_tuple(
                merged.get("FRUITSYS_POS_EXEMPT_WAREHOUSE_IDS")
                or merged.get("FRUITSYS_EXTERNAL_POS_WAREHOUSE_IDS"),
                (11,),
            )
        )
        for wh_id in configured_core_ids:
            existing = core_warehouses.get(wh_id)
            if existing is None:
                core_warehouses[wh_id] = WarehouseConfig(
                    fs_warehouse_id=wh_id,
                    name=f"Warehouse {wh_id}",
                    is_core_display=True,
                    has_external_pos=wh_id in external_pos_wh_ids,
                )
            else:
                core_warehouses[wh_id] = WarehouseConfig(
                    fs_warehouse_id=existing.fs_warehouse_id,
                    name=existing.name,
                    is_core_display=True,
                    has_external_pos=wh_id in external_pos_wh_ids,
                    fs_restaurant_id=existing.fs_restaurant_id,
                )
        for wh_id in external_pos_wh_ids:
            if wh_id not in core_warehouses:
                core_warehouses[wh_id] = WarehouseConfig(
                    fs_warehouse_id=wh_id,
                    name=f"Warehouse {wh_id}",
                    is_core_display=False,
                    has_external_pos=True,
                )

        ext_rest_ids = frozenset(
            _parse_int_tuple(
                merged.get("FRUITSYS_POS_EXEMPT_RESTAURANT_IDS")
                or merged.get("FRUITSYS_EXTERNAL_POS_RESTAURANT_IDS"),
                (),
            )
        )

        database_url = (
            merged.get("DATABASE_URL")
            or merged.get("FRUITSYS_DATABASE_URL")
            or ""
        )

        return cls(
            base_url=merged.get("FRUITSYS_BASE_URL", "https://cloud.fruitsys.hu").rstrip("/"),
            username=merged.get("FRUITSYS_USERNAME", ""),
            password=merged.get("FRUITSYS_PASSWORD", ""),
            remember_me=_parse_bool(merged.get("FRUITSYS_REMEMBER_ME"), True),
            database_url=database_url,
            timezone=merged.get("TZ", "Europe/Budapest"),
            restaurant_ids=_parse_int_tuple(
                merged.get("FRUITSYS_RESTAURANT_IDS"),
                (1, 2, 3, 4),
            ),
            core_warehouses=core_warehouses,
            snapshot_warehouse_ids=_parse_int_tuple(
                merged.get("FRUITSYS_SNAPSHOT_WAREHOUSE_IDS"),
                DEFAULT_ALL_WAREHOUSE_IDS,
            ),
            external_pos_restaurant_ids=ext_rest_ids,
            lookback_days=int(merged.get("FRUITSYS_LOOKBACK_DAYS", "3")),
            stock_doc_lookback_days=int(merged.get("FRUITSYS_STOCK_DOC_LOOKBACK_DAYS", "110")),
            http_timeout_seconds=float(merged.get("FRUITSYS_HTTP_TIMEOUT_SECONDS", "30")),
            rate_limit_min_ms=int(merged.get("FRUITSYS_RATE_LIMIT_MIN_MS", "250")),
            rate_limit_max_ms=int(merged.get("FRUITSYS_RATE_LIMIT_MAX_MS", "500")),
            max_relogin_attempts=int(merged.get("FRUITSYS_MAX_RELOGIN_ATTEMPTS", "2")),
            endpoints_override_json=merged.get("FRUITSYS_ENDPOINTS_OVERRIDE_JSON") or None,
            endpoints_override_file=merged.get("FRUITSYS_ENDPOINTS_OVERRIDE_FILE") or None,
            analytics_refresh_sql=merged.get("FRUITSYS_ANALYTICS_REFRESH_SQL") or None,
            alert_webhook_url=merged.get("ALERT_WEBHOOK_URL") or None,
            alert_slack_webhook_url=merged.get("ALERT_SLACK_WEBHOOK_URL") or None,
            telegram_bot_token=merged.get("TELEGRAM_BOT_TOKEN") or None,
            telegram_chat_id=merged.get("TELEGRAM_CHAT_ID") or None,
        )
