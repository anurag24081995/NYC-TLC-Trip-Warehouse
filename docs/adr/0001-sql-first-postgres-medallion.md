# ADR-0001: SQL-first warehouse on PostgreSQL with schema-per-layer medallion

* **Status:** Accepted
* **Date:** 2026-11-21

## Context

The goal is a data-engineering pipeline in which transformation logic,
validation and orchestration are written in SQL that a database team can own,
review and test. Volumes are modest: about 55k green-taxi trips per month, or
a few million rows over several years. Reproducibility on a laptop and in CI
matters more than horizontal scale.

## Decision

* Use **PostgreSQL 17** as both the processing engine and the serving store.
  Version 17 is needed for `MERGE ... WHEN NOT MATCHED BY SOURCE` and
  `RETURNING merge_action()`. Version 16 or later is needed for
  `pg_input_is_valid()`.
* Give each layer its own schema (`raw`, `stg`, `dw`, `mart`), plus `meta` for
  the control plane, `etl` for procedures and `util` for helpers. Privileges
  are granted per schema, so "analysts can't read bronze" is a single `GRANT`.
* Run orchestration **inside the database** (`etl.sp_run_batch`) and drive it
  with plain `psql` scripts. The only external code is a thin extractor.
* Run psql **inside the container** against a read-only bind mount of the
  repository, so no local Postgres client is needed.

## Consequences

* The pipeline needs only Docker and bash, and runs identically on Windows,
  Linux and CI.
* Transaction semantics (atomic publish, durable failure) come from the
  database, not from a scheduler's retry logic.
* One server can't scale past roughly hundreds of millions of rows without
  more work (partitioning is already in place; parallel workers and
  Citus/columnar storage would be the next steps).
* An external scheduler such as Airflow or cron would only need to call
  `scripts/pipeline.sh load <file>`. Each call is idempotent, so retries are safe.

## Alternatives considered

* **dbt.** It is excellent for the T in ELT, but run-level control, quarantine
  and atomic publish-or-rollback would live outside the model graph. Not
  chosen, because this project is about showing those mechanics in SQL.
* **DuckDB only.** Simpler, but there is no server-side procedural language,
  no concurrent readers during writes, and no roles.
