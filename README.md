# NYC TLC Trip Warehouse

[![ci](../../actions/workflows/ci.yml/badge.svg)](../../actions/workflows/ci.yml)
![PostgreSQL 17](https://img.shields.io/badge/PostgreSQL-17-336791?logo=postgresql&logoColor=white)
![SQL first](https://img.shields.io/badge/logic-100%25%20SQL%20%2F%20PL%2FpgSQL-informational)
![License: MIT](https://img.shields.io/badge/license-MIT-green)

A production-style, **SQL-first data warehouse** built on the public
[NYC Taxi & Limousine Commission trip records](https://www.nyc.gov/site/tlc/about/tlc-trip-record-data.page).
It ingests the monthly green-taxi files into a medallion architecture on
PostgreSQL 17 and models them as a Kimball star schema.

All transformation, validation, orchestration and testing is written in SQL and
PL/pgSQL. The only other code is a ~230-line Python extractor that downloads,
checksums and lands the files.

---

## What the project demonstrates

| Area | Implementation |
|---|---|
| **Idempotent, re-publication-safe loads** | Content-hash business key. A **partition-scoped `MERGE`** (PG17 `WHEN NOT MATCHED BY SOURCE`, `RETURNING merge_action()`) inserts, updates, and deletes trips withdrawn by a newer file version. Reloading identical data is a true no-op (0/0/0). |
| **Atomic publish, durable failure** | The whole batch runs in one subtransaction. On error it rolls back, then records a `FAILED` status and **COMMITs** it before re-raising. DQ evidence survives the rollback. |
| **Data-quality gate** | 12 declarative rules (`meta.dq_rule`). ERROR rules block publication with custom SQLSTATE **`TLDQ1`**, WARN rules alert. Eight row-level reject reasons send rows to a quarantine that keeps the raw record as `jsonb`. |
| **Metadata-driven validation** | `meta.ingest_contract` defines each column's type. Validation SQL is **generated** from it (`pg_input_is_valid`), with no per-row exception blocks. |
| **Dimensional modelling** | SCD2 zones made overlap-proof by an **`EXCLUDE USING gist`** constraint, role-playing date/time dimensions, a junk dimension with `NULLS NOT DISTINCT`, and unknown members. |
| **Physical design** | Monthly range partitions created on demand, BRIN plus B-tree indexes, `REFRESH MATERIALIZED VIEW CONCURRENTLY`. |
| **Operability** | Advisory-lock mutex, orphaned-run recovery, step telemetry, a run ledger, and a psql-native Flyway-style migration runner. |
| **Engineering hygiene** | 8 SQL test files and hermetic CI on committed real-data fixtures. The data dictionary is **generated from catalog comments**, and CI fails if it is stale. ADRs and a runbook are included. |

## Architecture

```mermaid
flowchart LR
    A[(TLC Parquet)] -->|extract_tlc.py<br/>sha256 + manifest| B[[CSV landing]]
    B -->|"\copy HEADER MATCH"| R[(raw<br/>TEXT, lineage)]
    R -->|"validate · type · hash · dedupe"| S[(stg)]
    R -.->|hard-rule failures| Q[(quarantine)]
    S -->|"SCD2 lookups · MERGE"| F[(dw.fact_trip<br/>monthly partitions)]
    D[(dw dims)] --> F
    F --> G{DQ gate}
    G -->|pass| M[(mart MVs)]
    G -.->|"fail · TLDQ1 · rollback"| X[(meta: FAILED + evidence)]
```

More detail: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) ·
[docs/DATA_QUALITY.md](docs/DATA_QUALITY.md) ·
[docs/DATA_DICTIONARY.md](docs/DATA_DICTIONARY.md) ·
[docs/RUNBOOK.md](docs/RUNBOOK.md) · [ADRs](docs/adr/)

## Quick start

**Prerequisites:** Docker (with Compose v2), bash (on Windows, Git Bash works),
and Python ≥ 3.10 with `pip install -r requirements.txt` for the extractor.
You don't need a local Postgres client, because psql runs inside the container.

```bash
# 1. Hermetic run on committed fixtures: deploy, six load scenarios, 8 test files (~1 min)
./scripts/pipeline.sh ci

# 2. Real data: download, land, and load three months (~170k trips, ~45 s)
./scripts/pipeline.sh run 2024-01 2024-02 2024-03

# 3. Explore
./scripts/pipeline.sh status
./scripts/pipeline.sh query sql/analytics/03_demand_anomalies_zscore.sql
./scripts/pipeline.sh psql          # interactive; port 5433 on the host
```

<details>
<summary>All pipeline commands</summary>

| Command | Purpose |
|---|---|
| `up` / `down` / `nuke` | Start Postgres; stop it; stop it and drop the volume |
| `deploy` | Apply migrations, routines, seeds and grants (idempotent) |
| `extract YYYY-MM ...` | Download and land months as contract CSV plus a manifest |
| `load-reference [csv]` | Refresh the zone snapshot and apply SCD2 (`EFFECTIVE_TS=` env var) |
| `load <csv> [--force]` | Load one landed file through every layer |
| `load-all [--force]` | Load every file in `data/landing` |
| `run YYYY-MM ...` | `up` + `deploy` + `extract` + `load-reference` + `load` |
| `test` | Run the SQL test suite |
| `ci` | Hermetic end-to-end run on fixtures (what CI runs) |
| `status` | Run history (`meta.v_run_summary`) |
| `query <file.sql>` | Run any SQL file, e.g. the analytics queries |
| `docs` | Regenerate `docs/DATA_DICTIONARY.md` from catalog comments |
| `psql` | Interactive shell |

</details>

## Repository layout

```
.
├── docker-compose.yml          PostgreSQL 17, repo mounted read-only at /workspace
├── ingestion/extract_tlc.py    download → sha256 → contract CSV + manifest (no business logic)
├── scripts/pipeline.sh         single entry point (local + CI)
├── sql/
│   ├── deploy.sql              ordered, idempotent deployment (migration ledger)
│   ├── lib/                    psql macros: apply_migration, grants
│   ├── migrations/             V001–V008: schemas, control plane, raw, stg, dw, fact, marts, docs
│   ├── routines/               R__*: casts, partitions, run API, loaders, MERGE, DQ, orchestration
│   ├── seeds/                  reference dimensions, DQ rule catalogue, calendar
│   ├── pipeline/               load_batch.sql, load_reference.sql (psql entry points)
│   ├── analytics/              8 showcase analytical queries
│   └── tools/                  data-dictionary generator
├── tests/
│   ├── run_tests.sql           suite runner
│   ├── sql/                    test_01 … test_08 (ASSERT-based)
│   └── fixtures/               real-data samples + synthetic defects + scenario files
├── docs/                       architecture, data quality, runbook, data dictionary, ADRs
└── .github/workflows/ci.yml
```

## Data model

`dw.fact_trip` has one row per completed trip and is range-partitioned by
month. Its dimensions:

| Dimension | Type | Notes |
|---|---|---|
| `dim_date` | Type 1, generated | Role-playing (pickup/dropoff). US federal holidays are computed by rule (nth/last weekday). |
| `dim_time` | Static, 1,440 rows | Role-playing. Includes day part and peak flags. |
| `dim_zone` | **SCD Type 2** | Version resolved as of `pickup_ts`. An exclusion constraint forbids overlapping versions. |
| `dim_vendor`, `dim_payment_type`, `dim_rate_code` | Type 1, seeded | From the TLC data dictionary. Unknown member `-1`. |
| `dim_trip_profile` | Junk | `trip_type × store_and_fwd_flag`, every combination including NULL. |

Serving layer: `mart.mv_daily_borough_kpi` (GROUPING SETS, p50/p90 durations,
card tip rate), `mart.mv_zone_hourly_profile` (demand heat map),
`mart.v_monthly_od_flow` (borough OD matrix with outbound share), and
`mart.v_payment_mix` (ROLLUP).

## Analytics showcase

| Query | Question | SQL techniques |
|---|---|---|
| [01](sql/analytics/01_daily_demand_rolling_trends.sql) | Daily demand trend | `ROWS` vs `RANGE` frames, `LAG(…, 7)`, MTD running totals, named `WINDOW`, date-spine join |
| [02](sql/analytics/02_top_routes_per_borough.sql) | Top routes per borough | `LATERAL` top-N per group, `percentile_cont` |
| [03](sql/analytics/03_demand_anomalies_zscore.sql) | Abnormal zone-days | Zone × date spine, **leave-one-out** same-weekday z-score from window sums |
| [04](sql/analytics/04_growth_streaks_gaps_and_islands.sql) | Longest growth streaks | Gaps-and-islands (difference of row numbers), week-over-week self-join |
| [05](sql/analytics/05_revenue_pareto_by_zone.sql) | Revenue concentration | Cumulative share, ABC classification, `ROLLUP`, `FILTER` |
| [06](sql/analytics/06_fare_model_regression_outliers.sql) | Fare model and outliers | `regr_slope/intercept/r2`, `percentile_cont(ARRAY[…])`, Tukey fences |
| [07](sql/analytics/07_tipping_behaviour_matrix.sql) | Tipping behaviour | `CUBE`, `GROUPING()`, `width_bucket`, `FILTER` pivot |
| [08](sql/analytics/08_airport_trip_economics.sql) | Airport yield | Role-playing dimension, `GROUPING SETS`, ratio of sums |

### Sample findings (Jan–Mar 2024, 167,567 trips)

- **Revenue is concentrated.** 19 of 234 pickup zones (8 %) produce **81 %** of
  revenue, led by East Harlem North and South, Morningside Heights, Elmhurst
  and Central Park.
- **Fare model.** Standard-rate fares fit **$4.71 + $4.30 per mile**
  (R² = 0.84). About 2 % of trips fall outside 3×IQR of the residuals; the
  worst is $674 for 16 miles.
- **Weather shows up in the data.** The strongest anomaly is East Harlem North
  on **13 Feb 2024**, with 191 trips against a same-weekday baseline of 415
  (z = −9.2). That is the day of the February 2024 nor'easter.
- **Tipping** (card only): 21 % of fare in Manhattan at midday, 23 % in the
  evening. In the Bronx, 69–85 % of card trips record no tip.
- **Trips to the airport** average a $45 ticket against $22 for non-airport
  trips, and reach about 16 mph against 9 mph.

## Data quality in practice

Profiling the real files turned up issues the pipeline now handles explicitly
(details in [DATA_QUALITY.md](docs/DATA_QUALITY.md#3-findings-in-the-real-data-2024-green-taxi-files)):

* 14 % of rows have a `total_amount` that is $1.00 or $3.75 below the sum of
  its components, because `extra` overlaps the surcharges. These rows get a
  soft warning, and the threshold is calibrated so the rule detects drift.
* 6 % of rows have no payment, rate or trip-type codes. They map to the
  unknown members.
* Pickups outside the service month (for example, 2023-12-31 rows in the
  January file) are quarantined.
* Odometer faults distort means, so the analytics use medians and speed filters.

```text
 run | month   | status    | landed | staged | rejected | inserted | updated | deleted | rules
-----+---------+-----------+--------+--------+----------+----------+---------+---------+------
   1 | 2024-01 | SUCCEEDED |  56551 |  56549 |        2 |    56549 |       0 |       0 | 12/12
   2 | 2024-02 | SUCCEEDED |  53577 |  53571 |        6 |    53571 |       0 |       0 | 12/12
   3 | 2024-03 | SUCCEEDED |  57457 |  57447 |       10 |    57447 |       0 |       0 | 12/12
```

## Testing and CI

`./scripts/pipeline.sh ci` runs the same sequence as GitHub Actions, with no
network access:

1. `deploy` twice (re-runnability)
2. Initial SCD2 zone load
3. January load, then February load
4. January again: **SKIPPED** (same checksum)
5. January `--force`: MERGE does **0 inserts, 0 updates, 0 deletes**
6. Republished January: **+25 inserted, −124 deleted** (99 withdrawn + 25 corrected)
7. A mislabelled file: **rejected by the DQ gate** (`TLDQ1`), nothing published
8. Test suite: deployment and privileges, layer reconciliation, dimensional
   integrity, SCD2 behaviour and the exclusion constraint, idempotency and
   supersede, every reject rule, DQ gate fail-closed behaviour, mart
   reconciliation

CI also fails if `docs/DATA_DICTIONARY.md` is stale, or if any analytics query
fails to execute.

## Performance notes

Measured on a laptop running Docker Desktop, for one 57k-row monthly file:

| Step | Time | Note |
|---|---|---|
| Land (temp → raw) | 0.4 s | |
| Stage | 2.4 s | Down from **8.6 s**: a `MATERIALIZED` CTE stops casts being re-evaluated, the contract check is generated SQL (**14× faster** than a jsonb unpivot), and raw jsonb is built only for rejects |
| MERGE into partition | 3.5 s first load / 0.9 s no-op rerun | FK-checked, 4 partitioned indexes |
| DQ gate (12 rules) | 0.4 s | |
| Mart refresh | 0.6 s | `CONCURRENTLY` |

Partition pruning confines date-filtered queries to one month. The BRIN index
on `pickup_ts` is **24 kB**, against 1.9 MB for the month's primary-key B-tree.

## Design decisions

| ADR | Decision |
|---|---|
| [0001](docs/adr/0001-sql-first-postgres-medallion.md) | SQL-first warehouse on PostgreSQL, schema-per-layer medallion |
| [0002](docs/adr/0002-idempotent-loads.md) | Content-hash key and partition-scoped MERGE for re-publication-safe loads |
| [0003](docs/adr/0003-local-wall-clock-timestamps.md) | Local wall-clock `timestamp`; the DST caveat is documented, not hidden |
| [0004](docs/adr/0004-transaction-boundaries.md) | Atomic batch, durable failure, best-effort marts |
| [0005](docs/adr/0005-metadata-driven-quality.md) | Metadata-driven ingest contract and DQ rules |

## Known limitations and next steps

- Only green taxis. Yellow and FHV would reuse the framework with their own contract rows and staging procedures.
- Step telemetry of failed runs is rolled back with the data (ADR-0004). `dblink` autonomous logging would keep it.
- The MERGE still checks foreign keys per row. For multi-year backfills, load into a detached partition and attach it.
- There is no scheduler. Each `pipeline.sh load` is idempotent, so cron or Airflow can call it directly.

## Data attribution

Trip data comes from the
[NYC Taxi & Limousine Commission](https://www.nyc.gov/site/tlc/about/tlc-trip-record-data.page),
published as NYC Open Data. The code is under the [MIT license](LICENSE). The
data is not covered by it.
