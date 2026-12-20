# Architecture

This document explains how data moves through the warehouse, where each
guarantee is enforced, and why the boundaries sit where they do. For the
reasoning behind individual choices see the [ADRs](adr/).

## 1. Context

| | |
|---|---|
| **Source** | NYC TLC Green Taxi trip records (monthly Parquet, about 50–60k rows per month in 2024) and the taxi zone lookup (CSV, 265 zones). |
| **Engine** | PostgreSQL 17, run with Docker Compose. Every transformation is SQL or PL/pgSQL. |
| **Non-SQL code** | One thin Python extractor that downloads the file, checksums it and maps Parquet onto the CSV contract. It holds no business logic. |
| **Consumers** | BI tools and analysts read `dw` and `mart` through the `tlc_analyst` role. |

## 2. Layered data flow

```mermaid
flowchart LR
    subgraph EXTRACT [ingestion/extract_tlc.py]
        P[(TLC Parquet<br/>CloudFront)] --> X[project to contract<br/>sha256 + manifest]
    end
    X -->|CSV + .manifest| L[[psql \copy<br/>HEADER MATCH]]

    subgraph PG [PostgreSQL 17]
        L --> T[(pg_temp.landing)]
        T -->|sp_land_raw| R[(raw.green_trip<br/>all TEXT)]
        R -->|sp_load_staging| S[(stg.green_trip<br/>typed + hashed)]
        R -->|hard-rule failures| Q[(stg.green_trip_reject<br/>reasons + raw jsonb)]
        S -->|sp_load_fact<br/>partition-scoped MERGE| F[(dw.fact_trip<br/>monthly partitions)]
        D[(dw.dim_*<br/>SCD1 / SCD2)] --> F
        F --> G{sp_run_dq<br/>DQ gate}
        G -->|pass: COMMIT| M[(mart.mv_*<br/>REFRESH CONCURRENTLY)]
        G -->|ERROR breach: ROLLBACK<br/>SQLSTATE TLDQ1| E[(meta.etl_run FAILED<br/>+ dq_result evidence)]
    end
```

| Layer | Schema | Contract | Written by |
|---|---|---|---|
| Landing | `pg_temp` | The CSV header must match the column list exactly (`COPY ... HEADER MATCH`). | psql `\copy` |
| Bronze | `raw` | Byte-faithful, everything `TEXT`, lineage `(source_file_id, source_row_num)`. Never updated. | `etl.sp_land_raw` |
| Silver | `stg` | Typed, valid, unique per file on `trip_hash`. `count(raw) = count(stg) + count(reject)`. | `etl.sp_load_staging` |
| Gold | `dw` | Star schema. FK-complete (unknown members, never NULL keys). One row per trip. | `etl.sp_load_fact`, `etl.sp_load_dim_zone` |
| Serving | `mart` | Aggregates that reconcile to `dw.fact_trip` (tested). | `etl.sp_refresh_marts` |
| Control | `meta` | Every file version, run, step, DQ outcome and migration. | All of the above |

## 3. Unit of work and transaction boundaries

One **run** loads one **file version**. `etl.sp_run_batch(run_id)` is the unit of work:

```
CALL etl.sp_run_batch(run_id)
 ├─ BEGIN (subtransaction)
 │   ├─ sp_land_raw       temp table → raw, check rows against the manifest
 │   ├─ sp_load_staging   contract check, cast, rules, hash, dedupe → stg / reject
 │   ├─ sp_load_fact      SCD2 as-of lookups → MERGE into one partition
 │   ├─ sp_run_dq         every active rule → meta.dq_result; ERROR breach raises TLDQ1
 │   └─ status = SUCCEEDED
 ├─ on error: ROLLBACK subtransaction → status = FAILED (+ DQ evidence) → COMMIT → re-raise
 ├─ COMMIT                                       ← the batch is published atomically here
 └─ sp_refresh_marts (best effort, CONCURRENTLY) → COMMIT
```

What this design guarantees:

* **All or nothing.** A failed run leaves no rows in raw, stg or dw.
  `tests/sql/test_07_dq_gate.sql` checks this.
* **Failures are recorded.** The FAILED status is committed before the error is
  re-raised, so the caller sees the error and the run log still has it.
* **The DQ evidence survives the rollback.** The rule results travel in the
  exception's `DETAIL` as JSON and are inserted again after the rollback.
* **Marts never block a publish.** A mart refresh failure becomes a WARNING.
  The fact data is already committed.

Trade-off (see [ADR-0004](adr/0004-transaction-boundaries.md)): the step-level
telemetry (`meta.etl_step_log`) of a *failed* run is rolled back together with
its data. The run-level row keeps the SQLSTATE, message and PL/pgSQL context.

## 4. Concurrency

* A **session-level advisory lock** (`etl.sp_acquire_pipeline_lock`)
  serialises pipelines. It survives the COMMITs inside `sp_run_batch` and is
  released if the client dies.
* A **partial unique index** on `meta.etl_run ((true)) WHERE status = 'RUNNING'`
  enforces "at most one run in flight" even if someone bypasses the lock.
* **Orphan recovery:** `etl.fn_begin_run` requires the lock. Any run still
  `RUNNING` at that point belongs to a dead session, so it is closed as FAILED.
* Readers are never blocked. Marts refresh `CONCURRENTLY`, and the fact MERGE
  only takes row locks inside one partition.

## 5. Idempotency and re-publication

TLC republishes historical files. The pipeline treats `(file_name, sha256)` as
a **file version**:

| Situation | Behaviour |
|---|---|
| Same name, same checksum | `SKIPPED` run, no work done. |
| Same checksum, `force=true` | Full reprocess. The MERGE finds every row unchanged, so it does no writes and creates no dead tuples. |
| Same name, **new** checksum | New `source_file` row. The MERGE inserts new trips, re-points lineage on unchanged trips, and **deletes trips that only earlier versions contained** (`WHEN NOT MATCHED BY SOURCE`, limited to that month's partition and that file's versions). |

The business key is `trip_hash`: an md5 of the full typed record, stored as a
`uuid`. TLC publishes no trip ID. See [ADR-0002](adr/0002-idempotent-loads.md).

## 6. Dimensional model

```mermaid
erDiagram
    fact_trip }o--|| dim_date         : "pickup_date_key / dropoff_date_key"
    fact_trip }o--|| dim_time         : "pickup_time_key / dropoff_time_key"
    fact_trip }o--|| dim_zone         : "pu_zone_sk / do_zone_sk (SCD2 as-of)"
    fact_trip }o--|| dim_vendor       : vendor_sk
    fact_trip }o--|| dim_payment_type : payment_type_sk
    fact_trip }o--|| dim_rate_code    : rate_code_sk
    fact_trip }o--|| dim_trip_profile : "trip_profile_sk (junk)"

    fact_trip {
        bigint trip_sk PK
        date pickup_date PK "partition key"
        uuid trip_hash UK "business key"
        numeric fare_amount
        numeric tip_amount
        numeric total_amount
        int trip_duration_sec
        bool is_refund
    }
    dim_zone {
        int zone_sk PK
        smallint location_id "natural key"
        text borough
        text zone_name
        timestamp valid_from
        timestamp valid_to
        bool is_current "generated"
    }
```

Modelling notes:

* **Grain:** one completed trip. Refunds and voids stay in the fact as negative rows (`is_refund`) so revenue nets correctly.
* **Role-playing dimensions:** `dim_date`, `dim_time` and `dim_zone` each appear twice (pickup and dropoff).
* **SCD Type 2 zones.** Overlapping versions are impossible, because an `EXCLUDE USING gist (location_id WITH =, tsrange(valid_from, valid_to) WITH &&)` constraint rejects them. Facts resolve the version valid at `pickup_ts`.
* **Junk dimension:** `dim_trip_profile` is the cartesian product of `trip_type × store_and_fwd_flag`, including NULLs. Its natural key is `UNIQUE NULLS NOT DISTINCT`.
* **Unknown members (`-1`)** in every dimension mean late or invalid codes never produce NULL foreign keys or lost rows. DQ rules `UNKNOWN_ZONE` and `UNKNOWN_VENDOR` track how often that happens.

## 7. Physical design

| Object | Choice | Why |
|---|---|---|
| `dw.fact_trip` | `PARTITION BY RANGE (pickup_date)`, monthly. Partitions are created on demand by `util.fn_ensure_monthly_partition`. | Partition pruning, and the MERGE is scoped to one child table. Retention can drop a whole month. |
| `dw.fact_trip_default` | DEFAULT partition, expected to stay empty | A safety net. DQ rule `DEFAULT_PARTITION_EMPTY` fails the batch if anything lands there. |
| `ix_fact_trip_pickup_ts_brin` | BRIN, `pages_per_range = 32` | Rows arrive in time order, so this gives range pruning at a fraction of a B-tree's size. |
| `trip_sk` | Explicit sequence, not IDENTITY | Direct inserts into a child partition (the MERGE target) still get keys. |
| `raw.green_trip` | `fillfactor = 100` | Insert-only table. |
| Staging statement | A single statement with data-modifying CTEs; `typed AS MATERIALIZED` | One scan, an atomic split into stg and reject, and each cast evaluated once (measured 8.6 s → 2.6 s per month). |
| Contract check | SQL generated from `meta.ingest_contract` and run with `EXECUTE` | Driven by metadata, but runs as plain column expressions with no per-row JSON unpivot. |
| Safe casts | PL/pgSQL around `pg_input_is_valid()` | No per-row subtransactions, and safe with constant arguments (an inlined SQL body would constant-fold the cast). |

## 8. Deployment model

`sql/deploy.sql` works like Flyway, but uses only psql:

* `V###__*.sql` files are applied once, each inside its own transaction, and recorded in `meta.schema_migration`. A psql `\if` guard skips files already applied.
* `R__*.sql` files are repeatable (`CREATE OR REPLACE`) and re-applied on every deploy.
* `S##__*.sql` files are idempotent seeds (`MERGE`). Removing a DQ rule deactivates it instead of deleting it.
* Grants are reasserted on every deploy, so privilege drift fixes itself.

Running a deploy twice in a row is part of CI (`cmd_ci`).
