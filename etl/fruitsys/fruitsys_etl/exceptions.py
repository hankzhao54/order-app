"""Domain exceptions for FruitSys ETL."""

from __future__ import annotations


class FruitSysError(Exception):
    """Base exception for FruitSys ETL failures."""


class LoginRequiredError(FruitSysError):
    """Raised when FruitSys serves an HTTP 200 login page instead of data."""


class AuthRetryExhaustedError(FruitSysError):
    """Raised when the per-run re-login attempt cap is exhausted (P0)."""


class EndpointNotConfiguredError(FruitSysError):
    """Raised when a pending endpoint is requested without a configured path."""


class ParseError(FruitSysError):
    """Raised when a FruitSys response payload or HTML fragment cannot be parsed."""


class ForbiddenSchemaError(FruitSysError):
    """Raised if any SQL attempts to target forbidden schemas (ordering.*, public.*, auth.*, storage.*, kitchen.*) or destructive DDL."""


class ForbiddenEndpointError(FruitSysError):
    """Raised if any HTTP request or discovery probe targets a blacklisted/mutating FruitSys endpoint (e.g. fogyas*.php or write/delete actions)."""
