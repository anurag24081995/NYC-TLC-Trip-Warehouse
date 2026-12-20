# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses
[Semantic Versioning](https://semver.org/).

## [Unreleased]

## [1.0.0] - 2026-11-21

### Added
- Medallion layout on PostgreSQL 17: `raw`, `stg`, `dw` and `mart`, plus the `meta`, `etl` and `util` schemas.
- psql-native migration runner (`sql/deploy.sql`) with a version ledger, repeatable routines and idempotent seeds.
- Thin extractor for NYC TLC green-taxi Parquet files: checksum, contract projection, manifest.
- Staging in one statement: contract validation generated from `meta.ingest_contract`, safe casts, hard and soft rules, content-hash business key, in-file deduplication, and a quarantine that keeps the raw record as jsonb.
- Star schema: role-playing date/time dimensions, an SCD2 zone dimension protected by an exclusion constraint, a junk dimension, and unknown members.
- `dw.fact_trip`, range-partitioned by month, loaded with a partition-scoped `MERGE` (insert, update, delete-on-supersede).
- Declarative DQ gate (`meta.dq_rule`, 12 rules) with custom SQLSTATE `TLDQ1`, and DQ evidence kept across rollback.
- Atomic batch orchestration with a durable FAILED status, an advisory-lock mutex and orphaned-run recovery.
- Serving marts: daily borough KPIs (GROUPING SETS), zone hourly profile, OD flows, payment mix (ROLLUP).
- Eight analytics showcase queries (rolling windows, LATERAL top-N, leave-one-out z-scores, gaps-and-islands, Pareto/ABC, regression, CUBE, GROUPING SETS).
- SQL test suite (8 files), hermetic CI on committed real-data fixtures, and a data dictionary generated from catalog comments.

### Performance
- Staging for a 57k-row month went from 8.6 s to 2.6 s: a `MATERIALIZED` typed CTE stops repeated cast evaluation, generated contract SQL replaces the jsonb unpivot, and raw jsonb is built only for rejected rows.

### Fixed
- Safe-cast helpers no longer raise on constant arguments. Inlined SQL bodies let the planner constant-fold the guarded cast, so they are now PL/pgSQL.
