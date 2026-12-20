/* =============================================================================
   V001 — Schemas, extensions, roles
   -----------------------------------------------------------------------------
   Layering (medallion, one schema per layer so privileges follow the layer):
     raw   bronze  : byte-faithful landing; every business column is TEXT
     stg   silver  : typed, validated, de-duplicated; rejects quarantined
     dw    gold    : Kimball star schema (conformed dims, partitioned fact)
     mart  serve   : materialized aggregates and BI-facing views
     etl           : orchestration procedures (the only writers to dw)
     meta          : control plane (files, runs, steps, DQ, migrations)
     util          : generic helpers, no business logic
   ============================================================================= */

-- btree_gist lets an EXCLUDE constraint combine "=" on scalars with "&&" on
-- ranges; used to make overlapping SCD2 versions physically impossible.
CREATE EXTENSION IF NOT EXISTS btree_gist;

CREATE SCHEMA IF NOT EXISTS util;
CREATE SCHEMA IF NOT EXISTS raw;
CREATE SCHEMA IF NOT EXISTS stg;
CREATE SCHEMA IF NOT EXISTS dw;
CREATE SCHEMA IF NOT EXISTS mart;
CREATE SCHEMA IF NOT EXISTS etl;

COMMENT ON SCHEMA meta IS 'Control plane: source files, ETL runs/steps, ingest contracts, data-quality rules and results, migration ledger.';
COMMENT ON SCHEMA util IS 'Generic, side-effect-free helpers (safe casts, partition management). No business rules.';
COMMENT ON SCHEMA raw  IS 'Bronze. Source rows exactly as delivered (all TEXT) plus lineage columns. Never updated.';
COMMENT ON SCHEMA stg  IS 'Silver. Typed, validated, hashed and de-duplicated rows; rejected rows quarantined with reasons.';
COMMENT ON SCHEMA dw   IS 'Gold. Kimball star schema: conformed dimensions and the range-partitioned trip fact.';
COMMENT ON SCHEMA mart IS 'Serving layer. Materialized aggregates and views designed for BI tools and analysts.';
COMMENT ON SCHEMA etl  IS 'Pipeline procedures. Owns every write into stg/dw/mart.';

-- Cluster-level roles: CREATE ROLE has no IF NOT EXISTS, so guard explicitly.
DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = 'tlc_etl') THEN
        CREATE ROLE tlc_etl NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = 'tlc_analyst') THEN
        CREATE ROLE tlc_analyst NOLOGIN;
    END IF;
END
$$;

COMMENT ON ROLE tlc_etl     IS 'Pipeline service role. Grant to the login used by the scheduler.';
COMMENT ON ROLE tlc_analyst IS 'Read-only access to dw and mart. Grant to BI / analyst logins.';

-- Hardening: nobody gets to create objects in public; functions are not
-- executable by PUBLIC by default (EXECUTE is granted explicitly in grants.psql).
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON ROUTINES FROM PUBLIC;

ALTER DEFAULT PRIVILEGES IN SCHEMA dw, mart GRANT SELECT ON TABLES TO tlc_analyst;
ALTER DEFAULT PRIVILEGES IN SCHEMA meta, raw, stg, dw GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO tlc_etl;
ALTER DEFAULT PRIVILEGES IN SCHEMA util, meta, etl GRANT EXECUTE ON ROUTINES TO tlc_etl;
