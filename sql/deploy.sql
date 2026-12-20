/* =============================================================================
   deploy.sql — idempotent, ordered database deployment
   -----------------------------------------------------------------------------
   Usage   : psql -X -v ON_ERROR_STOP=1 -f sql/deploy.sql
   Model   : Flyway-style.
               V### migrations  -> applied exactly once, each in its own
                                   transaction, recorded in meta.schema_migration
               R__ routines     -> re-applied on every deploy (CREATE OR REPLACE)
               seeds            -> idempotent upserts of reference data
   Rule    : never edit an applied V### file. Ship a new one.
   ============================================================================= */
\set ON_ERROR_STOP on
\set QUIET on
SET client_min_messages = warning;

\echo '==> bootstrap migration ledger'
CREATE SCHEMA IF NOT EXISTS meta;
CREATE TABLE IF NOT EXISTS meta.schema_migration (
    version      text        PRIMARY KEY,
    description  text        NOT NULL,
    applied_at   timestamptz NOT NULL DEFAULT clock_timestamp(),
    applied_by   text        NOT NULL DEFAULT current_user
);

\echo '==> versioned migrations'
\set version V001
\set description 'schemas, extensions, roles'
\set migration_file ../migrations/V001__schemas_extensions_roles.sql
\ir lib/apply_migration.psql

\set version V002
\set description 'control plane: files, runs, steps, contracts, data quality'
\set migration_file ../migrations/V002__meta_control_plane.sql
\ir lib/apply_migration.psql

\set version V003
\set description 'raw (bronze) landing tables'
\set migration_file ../migrations/V003__raw_layer.sql
\ir lib/apply_migration.psql

\set version V004
\set description 'staging (silver) typed + quarantine tables'
\set migration_file ../migrations/V004__staging_layer.sql
\ir lib/apply_migration.psql

\set version V005
\set description 'warehouse dimensions (incl. SCD2 zone)'
\set migration_file ../migrations/V005__dw_dimensions.sql
\ir lib/apply_migration.psql

\set version V006
\set description 'warehouse fact: range-partitioned fact_trip'
\set migration_file ../migrations/V006__dw_fact_trip.sql
\ir lib/apply_migration.psql

\set version V007
\set description 'consumption marts (materialized views + views)'
\set migration_file ../migrations/V007__marts.sql
\ir lib/apply_migration.psql

\set version V008
\set description 'column-level documentation'
\set migration_file ../migrations/V008__column_documentation.sql
\ir lib/apply_migration.psql

\echo '==> repeatable routines'
\ir routines/R__util.sql
\ir routines/R__meta_api.sql
\ir routines/R__dim_loaders.sql
\ir routines/R__sp_load_staging.sql
\ir routines/R__sp_load_fact.sql
\ir routines/R__sp_run_dq.sql
\ir routines/R__sp_orchestration.sql
\ir routines/R__views_meta.sql

\echo '==> seeds'
\ir seeds/S01__reference_dimensions.sql
\ir seeds/S02__dq_rules.sql
\ir seeds/S03__calendar.sql

\echo '==> grants'
\ir lib/grants.psql

\echo '==> deploy complete'
SELECT version, description, applied_at::timestamp(0) AS applied_at
FROM meta.schema_migration
ORDER BY version;
