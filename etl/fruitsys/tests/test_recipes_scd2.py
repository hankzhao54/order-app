"""Tests for SCD2 recipe versioning (`fruitsys.recipe_versions`) + current `fruitsys.recipe_lines`."""

from __future__ import annotations

from datetime import date
from decimal import Decimal

import httpx

from fruitsys_etl.client import FruitSysClient
from fruitsys_etl.config import Settings
from fruitsys_etl.sync import FruitSysSyncRunner, SyncOptions
from tests.fake_db import InMemoryStore
from tests.fixtures import AUTHENTICATED_INDEX_HTML


def test_scd2_recipe_initial_idempotent_modify_and_remove() -> None:
    recipes_payload: list[dict[str, object]] = [
        {"termekid": 501, "termeknev": "Vörös Ramen", "alapanyagid": 101, "alapanyagnev": "Tészta", "tipus": "product", "mennyiseg": "0,160"},
        {"termekid": 501, "termeknev": "Vörös Ramen", "alapanyagid": 102, "alapanyagnev": "Császár", "tipus": "product", "mennyiseg": "0,080"},
    ]

    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/raktar/index.php":
            return httpx.Response(200, text=AUTHENTICATED_INDEX_HTML)
        if request.url.path == "/raktar/recepturatetelek_query.php":
            return httpx.Response(200, json=recipes_payload)
        return httpx.Response(404)

    settings = Settings(
        username="ro",
        password="pw",
        restaurant_ids=(1,),
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
    )
    store = InMemoryStore()
    client = FruitSysClient(
        base_url=settings.base_url,
        username="ro",
        password="pw",
        rate_limit_min_ms=0,
        rate_limit_max_ms=0,
        transport=httpx.MockTransport(handler),
        sleep_fn=lambda _: None,
    )
    runner = FruitSysSyncRunner(settings=settings, client=client, store=store)

    with client:
        # Day 1: initial load
        d1 = date(2026, 12, 20)
        s1 = runner.run(SyncOptions(run_date=d1, only_stages=frozenset({"recipes"})))
        assert s1.rows_upserted == 2
        assert s1.rows_skipped == 0
        assert len(store.recipe_versions) == 2
        assert len(store.recipe_lines[1]) == 2
        assert all(v.effective_from == d1 and v.effective_to is None for v in store.recipe_versions)

        # Day 2: identical recipes -> 100% idempotent skip
        d2 = date(2026, 12, 21)
        s2 = runner.run(SyncOptions(run_date=d2, only_stages=frozenset({"recipes"})))
        assert s2.rows_upserted == 0
        assert s2.rows_skipped == 2
        assert len(store.recipe_versions) == 2

        # Day 3: ingredient 101 modified (0.160 -> 0.180); ingredient 102 removed!
        d3 = date(2026, 12, 25)
        recipes_payload = [
            {"termekid": 501, "termeknev": "Vörös Ramen", "alapanyagid": 101, "alapanyagnev": "Tészta", "tipus": "product", "mennyiseg": "0,180"},
        ]
        s3 = runner.run(SyncOptions(run_date=d3, only_stages=frozenset({"recipes"})))
        assert s3.rows_skipped == 0

        # Active `fruitsys.recipe_lines` reflects only current ingredient 101 (0.180)
        assert len(store.recipe_lines[1]) == 1
        assert store.recipe_lines[1][0].qty == Decimal("0.180")

        # Historical SCD2 versions preserved without rewriting history
        ing101 = [v for v in store.recipe_versions if v.fs_ingredient_id == 101]
        ing102 = [v for v in store.recipe_versions if v.fs_ingredient_id == 102]
        assert len(ing101) == 2
        assert ing101[0].qty == Decimal("0.160")
        assert ing101[0].effective_from == d1
        assert ing101[0].effective_to == date(2026, 12, 24)
        assert ing101[1].qty == Decimal("0.180")
        assert ing101[1].effective_from == d3
        assert ing101[1].effective_to is None

        assert len(ing102) == 1
        assert ing102[0].qty == Decimal("0.080")
        assert ing102[0].effective_from == d1
        assert ing102[0].effective_to == date(2026, 12, 24)

        # Same-day second change updates current-day row cleanly
        recipes_payload = [
            {"termekid": 501, "termeknev": "Vörös Ramen", "alapanyagid": 101, "alapanyagnev": "Tészta", "tipus": "product", "mennyiseg": "0,185"},
        ]
        runner.run(SyncOptions(run_date=d3, only_stages=frozenset({"recipes"})))
        ing101_after = [v for v in store.recipe_versions if v.fs_ingredient_id == 101]
        assert len(ing101_after) == 2
        assert ing101_after[1].qty == Decimal("0.185")
        assert ing101_after[1].effective_from == d3
        assert ing101_after[1].effective_to is None
