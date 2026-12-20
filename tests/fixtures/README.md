# Test fixtures

Small, deterministic samples of **real** NYC TLC green-taxi data. CI runs
against these with no network access.

| File | Contents | Scenario it drives |
|---|---|---|
| `taxi_zone_lookup.csv` | The TLC zone lookup, unmodified | Initial SCD2 load |
| `green_tripdata_2024-01.csv` | 3,000 real Jan-2024 trips (every out-of-period and negative-total row is included first, then a hash-ordered sample), plus **5 synthetic defect rows** and **1 exact duplicate** | Every hard reject rule, the quarantine, soft warnings |
| `green_tripdata_2024-02.csv` | 2,000 real Feb-2024 trips | Second partition, multi-month marts |
| `republished/green_tripdata_2024-01.csv` | The January fixture with 100 real trips withdrawn and 25 trips "corrected" (`payment_type` back-filled). It has the **same `file_name`** and a new checksum. | Supersede: MERGE delete and insert |
| `failing/green_tripdata_2024-03.csv` | 200 February trips **declared as March** | DQ gate failure (`REJECT_RATE`), atomic rollback, evidence kept |

Each CSV has a `.manifest` (`file_name`, `file_sha256`, `service_month`,
`expected_rows`). CSVs are marked `-text` in `.gitattributes`, so Git never
rewrites their line endings and the pinned checksums stay valid.

## Synthetic rows (appended to January)

| Defect | Expected reason(s) |
|---|---|
| `fare_amount = '12.x0'` | `MALFORMED:fare_amount` |
| `pickup_datetime = '2024-01-32 25:61:00'` | `MALFORMED:pickup_datetime`, `MISSING_PICKUP_TS` |
| `store_and_fwd_flag = 'X'` | `INVALID_STORE_AND_FWD_FLAG` |
| dropoff 30 min before pickup | `NEGATIVE_DURATION` |
| `passenger_count = 99999` | `MALFORMED:passenger_count` (smallint overflow) |
| copy of the last real row | `DUPLICATE_IN_FILE` |

## Rebuilding

```bash
python ingestion/extract_tlc.py --months 2024-01 2024-02
python tests/fixtures/build_fixtures.py
```

The sampling is deterministic (`hash(row_number, 42)` ordering), so a rebuild
from the same upstream files produces byte-identical CSVs.
