"""Allow execution via `python -m fruitsys_etl`."""

from __future__ import annotations

from fruitsys_etl.cli import main

if __name__ == "__main__":
    raise SystemExit(main())
