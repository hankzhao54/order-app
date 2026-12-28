"""Pure Python headless FruitSys daily incremental ETL client for order-app-db."""

from __future__ import annotations

from fruitsys_etl.exceptions import ForbiddenEndpointError

__all__ = ["__version__", "ForbiddenEndpointError"]

__version__ = "0.2.0"
