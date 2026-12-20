"""Extract NYC TLC trip records and land them as contract-conformant CSV.

This is the only non-SQL step in the pipeline, and it is deliberately thin:
download, checksum, project onto the ingest contract, write CSV + manifest.
No business logic lives here. Validation, typing, conformance and modelling
all happen in Postgres (see sql/).

Outputs (all under --data-dir, git-ignored):
    source/<file>.parquet                  upstream artefact, cached
    landing/green_tripdata_YYYY-MM.csv     header = contract column names
    landing/green_tripdata_YYYY-MM.manifest  key=value: file_name, file_sha256,
                                            service_month, expected_rows
    reference/taxi_zone_lookup.csv         zone lookup

Usage:
    python ingestion/extract_tlc.py --months 2024-01 2024-02 2024-03
    python ingestion/extract_tlc.py --from 2023-01 --to 2023-12
"""

from __future__ import annotations

import argparse
import hashlib
import logging
import re
import sys
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path

import duckdb

LOG = logging.getLogger("extract_tlc")

BASE_URL = "https://d37ci6vzurychx.cloudfront.net"
TRIP_URL = BASE_URL + "/trip-data/{service}_tripdata_{month}.parquet"
ZONE_URL = BASE_URL + "/misc/taxi_zone_lookup.csv"
USER_AGENT = "nyc-tlc-warehouse-extractor/1.0"


@dataclass(frozen=True)
class ContractColumn:
    name: str          # column name in the landed CSV / raw table
    source: str        # column name in the upstream parquet
    integral: bool     # contract type is an integer type


# Must stay in lock-step with meta.ingest_contract (V002) and the \copy column
# list in sql/pipeline/load_batch.sql. HEADER MATCH enforces the latter at load.
GREEN_CONTRACT: tuple[ContractColumn, ...] = (
    ContractColumn("vendor_id", "VendorID", True),
    ContractColumn("pickup_datetime", "lpep_pickup_datetime", False),
    ContractColumn("dropoff_datetime", "lpep_dropoff_datetime", False),
    ContractColumn("store_and_fwd_flag", "store_and_fwd_flag", False),
    ContractColumn("rate_code_id", "RatecodeID", True),
    ContractColumn("pu_location_id", "PULocationID", True),
    ContractColumn("do_location_id", "DOLocationID", True),
    ContractColumn("passenger_count", "passenger_count", True),
    ContractColumn("trip_distance", "trip_distance", False),
    ContractColumn("fare_amount", "fare_amount", False),
    ContractColumn("extra", "extra", False),
    ContractColumn("mta_tax", "mta_tax", False),
    ContractColumn("tip_amount", "tip_amount", False),
    ContractColumn("tolls_amount", "tolls_amount", False),
    ContractColumn("ehail_fee", "ehail_fee", False),
    ContractColumn("improvement_surcharge", "improvement_surcharge", False),
    ContractColumn("total_amount", "total_amount", False),
    ContractColumn("payment_type", "payment_type", True),
    ContractColumn("trip_type", "trip_type", True),
    ContractColumn("congestion_surcharge", "congestion_surcharge", False),
    ContractColumn("cbd_congestion_fee", "cbd_congestion_fee", False),
)

MONTH_RE = re.compile(r"^\d{4}-(0[1-9]|1[0-2])$")


def month_range(start: str, end: str) -> list[str]:
    y, m = map(int, start.split("-"))
    ey, em = map(int, end.split("-"))
    months: list[str] = []
    while (y, m) <= (ey, em):
        months.append(f"{y:04d}-{m:02d}")
        y, m = (y + 1, 1) if m == 12 else (y, m + 1)
    return months


def sha256_of(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def download(url: str, target: Path, *, refresh: bool, attempts: int = 4) -> Path:
    """Download url to target atomically (tmp file + rename), with retry/backoff."""
    if target.exists() and not refresh:
        LOG.info("cached   %s", target.name)
        return target
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp = target.with_suffix(target.suffix + ".part")
    request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    for attempt in range(1, attempts + 1):
        try:
            LOG.info("download %s (attempt %d)", url, attempt)
            with urllib.request.urlopen(request, timeout=120) as resp, tmp.open("wb") as out:
                while chunk := resp.read(1 << 20):
                    out.write(chunk)
            tmp.replace(target)
            return target
        except urllib.error.HTTPError as exc:
            if exc.code in (403, 404):
                raise FileNotFoundError(f"{url} not published (HTTP {exc.code})") from exc
            err: Exception = exc
        except (urllib.error.URLError, TimeoutError, ConnectionError) as exc:
            err = exc
        tmp.unlink(missing_ok=True)
        if attempt == attempts:
            raise RuntimeError(f"giving up on {url}: {err}") from err
        time.sleep(2**attempt)
    raise AssertionError("unreachable")


def build_projection(con: duckdb.DuckDBPyConnection, parquet: Path) -> str:
    """SELECT list mapping the parquet schema onto the contract.

    * missing source columns become NULL (e.g. cbd_congestion_fee before 2025)
    * integral contract columns stored upstream as DOUBLE are emitted as
      integers only when the value is whole; otherwise the original value is
      kept so Postgres quarantines it as MALFORMED instead of us rounding it.
    """
    present = {
        row[0].lower(): row[0]
        for row in con.execute("DESCRIBE SELECT * FROM read_parquet(?)", [str(parquet)]).fetchall()
    }
    exprs: list[str] = []
    for col in GREEN_CONTRACT:
        src = present.get(col.source.lower())
        if src is None:
            LOG.warning("%s: source column %s absent -> NULL", parquet.name, col.source)
            exprs.append(f"NULL AS {col.name}")
            continue
        quoted = f'"{src}"'
        if col.integral:
            exprs.append(
                f"CASE WHEN {quoted} = trunc({quoted}) THEN CAST(CAST({quoted} AS BIGINT) AS VARCHAR) "
                f"ELSE CAST({quoted} AS VARCHAR) END AS {col.name}"
            )
        else:
            exprs.append(f"{quoted} AS {col.name}")
    return ",\n       ".join(exprs)


def land_month(service: str, month: str, data_dir: Path, *, refresh: bool) -> Path | None:
    file_name = f"{service}_tripdata_{month}.parquet"
    try:
        parquet = download(TRIP_URL.format(service=service, month=month),
                           data_dir / "source" / file_name, refresh=refresh)
    except FileNotFoundError as exc:
        LOG.warning("%s", exc)
        return None

    landing = data_dir / "landing"
    landing.mkdir(parents=True, exist_ok=True)
    csv_path = landing / f"{service}_tripdata_{month}.csv"
    manifest = csv_path.with_suffix(".manifest")

    con = duckdb.connect()
    try:
        projection = build_projection(con, parquet)
        rows = con.execute("SELECT count(*) FROM read_parquet(?)", [str(parquet)]).fetchone()[0]
        con.execute(
            f"COPY (SELECT {projection} FROM read_parquet('{parquet.as_posix()}')) "
            f"TO '{csv_path.as_posix()}' "
            "(FORMAT csv, HEADER true, TIMESTAMPFORMAT '%Y-%m-%d %H:%M:%S')"
        )
    finally:
        con.close()

    manifest.write_text(
        "\n".join(
            [
                f"file_name={file_name}",
                f"file_sha256={sha256_of(parquet)}",
                f"service_month={month}-01",
                f"expected_rows={rows}",
            ]
        )
        + "\n",
        encoding="utf-8",
        newline="\n",
    )
    LOG.info("landed   %s (%s rows)", csv_path.name, f"{rows:,}")
    return csv_path


def parse_args(argv: list[str]) -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sel = p.add_mutually_exclusive_group(required=True)
    sel.add_argument("--months", nargs="+", metavar="YYYY-MM")
    sel.add_argument("--from", dest="start", metavar="YYYY-MM")
    p.add_argument("--to", dest="end", metavar="YYYY-MM")
    p.add_argument("--service", default="green", choices=["green"])
    p.add_argument("--data-dir", type=Path, default=Path(__file__).resolve().parent.parent / "data")
    p.add_argument("--refresh", action="store_true", help="re-download even if cached")
    args = p.parse_args(argv)

    if args.start:
        if not args.end:
            p.error("--from requires --to")
        args.months = month_range(args.start, args.end)
    bad = [m for m in args.months if not MONTH_RE.match(m)]
    if bad:
        p.error(f"invalid month(s): {', '.join(bad)} (expected YYYY-MM)")
    return args


def main(argv: list[str] | None = None) -> int:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)-7s %(message)s", datefmt="%H:%M:%S")
    args = parse_args(sys.argv[1:] if argv is None else argv)

    download(ZONE_URL, args.data_dir / "reference" / "taxi_zone_lookup.csv", refresh=True)

    landed = [land_month(args.service, m, args.data_dir, refresh=args.refresh) for m in args.months]
    missing = [m for m, p in zip(args.months, landed) if p is None]
    if missing:
        LOG.error("not available upstream: %s", ", ".join(missing))
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
