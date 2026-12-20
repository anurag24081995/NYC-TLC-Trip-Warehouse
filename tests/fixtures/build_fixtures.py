"""Rebuild the committed CI fixtures from real TLC files.

Fixtures are small, deterministic samples of genuine green-taxi data, plus a
handful of clearly synthetic rows that exercise reject paths the real files
rarely hit (malformed values, duplicates). Re-run only when the contract
changes:

    python ingestion/extract_tlc.py --months 2024-01 2024-02
    python tests/fixtures/build_fixtures.py
"""

from __future__ import annotations

import csv
import hashlib
import shutil
import sys
from pathlib import Path

import duckdb

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "ingestion"))
from extract_tlc import GREEN_CONTRACT, build_projection  # noqa: E402

SOURCE = ROOT / "data" / "source"
OUT = Path(__file__).resolve().parent
SAMPLE_ROWS = {"2024-01": 3000, "2024-02": 2000}

COLUMNS = [c.name for c in GREEN_CONTRACT]

# Synthetic rows (appended to January). Each targets one hard rule.
SYNTHETIC = [
    # MALFORMED:fare_amount
    {"vendor_id": "2", "pickup_datetime": "2024-01-15 10:00:00", "dropoff_datetime": "2024-01-15 10:10:00",
     "store_and_fwd_flag": "N", "pu_location_id": "74", "do_location_id": "75", "fare_amount": "12.x0",
     "total_amount": "15.00"},
    # MALFORMED:pickup_datetime (+ MISSING_PICKUP_TS)
    {"vendor_id": "2", "pickup_datetime": "2024-01-32 25:61:00", "dropoff_datetime": "2024-01-15 10:10:00",
     "store_and_fwd_flag": "N", "pu_location_id": "74", "do_location_id": "75", "fare_amount": "10.00",
     "total_amount": "11.00"},
    # INVALID_STORE_AND_FWD_FLAG
    {"vendor_id": "1", "pickup_datetime": "2024-01-20 08:00:00", "dropoff_datetime": "2024-01-20 08:20:00",
     "store_and_fwd_flag": "X", "pu_location_id": "41", "do_location_id": "42", "fare_amount": "18.40",
     "total_amount": "20.40"},
    # NEGATIVE_DURATION
    {"vendor_id": "2", "pickup_datetime": "2024-01-21 09:30:00", "dropoff_datetime": "2024-01-21 09:00:00",
     "store_and_fwd_flag": "N", "pu_location_id": "166", "do_location_id": "41", "fare_amount": "9.30",
     "total_amount": "10.30"},
    # MALFORMED:passenger_count (out of smallint range)
    {"vendor_id": "2", "pickup_datetime": "2024-01-22 11:00:00", "dropoff_datetime": "2024-01-22 11:15:00",
     "store_and_fwd_flag": "N", "pu_location_id": "75", "do_location_id": "74", "passenger_count": "99999",
     "fare_amount": "11.00", "total_amount": "12.00"},
]


def write_manifest(csv_path: Path, file_name: str, month: str) -> None:
    rows = sum(1 for _ in csv_path.open(encoding="utf-8")) - 1
    sha = hashlib.sha256(csv_path.read_bytes()).hexdigest()
    csv_path.with_suffix(".manifest").write_text(
        f"file_name={file_name}\nfile_sha256={sha}\nservice_month={month}-01\nexpected_rows={rows}\n",
        encoding="utf-8", newline="\n",
    )


def sample_month(con: duckdb.DuckDBPyConnection, month: str, n: int) -> Path:
    parquet = SOURCE / f"green_tripdata_{month}.parquet"
    if not parquet.exists():
        sys.exit(f"{parquet} missing: run ingestion/extract_tlc.py --months {month} first")
    projection = build_projection(con, parquet)
    target = OUT / f"green_tripdata_{month}.csv"
    # Deterministic sample: every out-of-period / negative row (the interesting
    # tail) + a hash-ordered slice of the rest. hash() is stable across runs.
    con.execute(f"""
        COPY (
            WITH p AS (
                SELECT {projection}, row_number() OVER () AS rn
                FROM read_parquet('{parquet.as_posix()}')
            )
            SELECT * EXCLUDE (rn, k) FROM (
                SELECT *, CASE
                    WHEN strftime(CAST(pickup_datetime AS TIMESTAMP), '%Y-%m') <> '{month}' THEN 0
                    WHEN total_amount < 0 THEN 1
                    ELSE 2 END AS k
                FROM p
            )
            ORDER BY k, hash(rn, 42)
            LIMIT {n}
        ) TO '{target.as_posix()}' (FORMAT csv, HEADER true, TIMESTAMPFORMAT '%Y-%m-%d %H:%M:%S')
    """)
    return target


def main() -> None:
    con = duckdb.connect()
    jan = sample_month(con, "2024-01", SAMPLE_ROWS["2024-01"])
    feb = sample_month(con, "2024-02", SAMPLE_ROWS["2024-02"])

    with jan.open(encoding="utf-8", newline="") as fh:
        jan_rows = list(csv.DictReader(fh))

    with jan.open("a", encoding="utf-8", newline="") as fh:
        writer = csv.DictWriter(fh, fieldnames=COLUMNS, lineterminator="\n")
        for row in SYNTHETIC:
            writer.writerow({c: row.get(c, "") for c in COLUMNS})
        writer.writerow(jan_rows[-1])            # DUPLICATE_IN_FILE (exact copy)

    write_manifest(jan, "green_tripdata_2024-01.parquet", "2024-01")
    write_manifest(feb, "green_tripdata_2024-02.parquet", "2024-02")

    # Simulated TLC re-publication of January: same file_name, new checksum.
    # 100 trips withdrawn, 25 trips corrected (payment_type back-filled).
    repub_dir = OUT / "republished"
    repub_dir.mkdir(exist_ok=True)
    repub = repub_dir / jan.name
    with jan.open(encoding="utf-8", newline="") as fh:
        rows = list(csv.DictReader(fh))
    kept = rows[:-106] + rows[-6:]                # drop 100 real rows, keep synthetic tail
    corrected = 0
    for row in kept:
        if corrected < 25 and row["payment_type"] == "" and row["pickup_datetime"].startswith("2024-01"):
            row["payment_type"] = "1"
            corrected += 1
    with repub.open("w", encoding="utf-8", newline="") as fh:
        writer = csv.DictWriter(fh, fieldnames=COLUMNS, lineterminator="\n")
        writer.writeheader()
        writer.writerows(kept)
    write_manifest(repub, "green_tripdata_2024-01.parquet", "2024-01")

    # A file the DQ gate must reject: February trips declared as March, so every
    # row is OUT_OF_SERVICE_PERIOD and REJECT_RATE (ERROR, 5%) is breached.
    failing_dir = OUT / "failing"
    failing_dir.mkdir(exist_ok=True)
    failing = failing_dir / "green_tripdata_2024-03.csv"
    with feb.open(encoding="utf-8", newline="") as src, failing.open("w", encoding="utf-8", newline="") as dst:
        for i, line in enumerate(src):
            if i > 200:
                break
            dst.write(line)
    write_manifest(failing, "green_tripdata_2024-03.parquet", "2024-03")

    zones = ROOT / "data" / "reference" / "taxi_zone_lookup.csv"
    shutil.copyfile(zones, OUT / "taxi_zone_lookup.csv")
    print(f"fixtures rebuilt in {OUT} (corrected={corrected})")


if __name__ == "__main__":
    main()
