/* =============================================================================
   load_reference.sql — refresh the taxi-zone snapshot and apply SCD2
   -----------------------------------------------------------------------------
   psql -X -f sql/pipeline/load_reference.sql \
        -v zones_csv=/workspace/data/reference/taxi_zone_lookup.csv \
        [-v effective_ts='2025-01-01 00:00:00']
   Runs in one transaction: snapshot and dimension change together or not at all.
   ============================================================================= */
\set ON_ERROR_STOP on
\set QUIET on
\pset footer off

\if :{?zones_csv}
\else
    DO $$ BEGIN RAISE EXCEPTION 'missing -v zones_csv'; END $$;
\endif
\if :{?effective_ts}
\else
    \set effective_ts ''
\endif

CALL etl.sp_acquire_pipeline_lock();

BEGIN;

TRUNCATE raw.taxi_zone;

-- TLC header is "LocationID","Borough","Zone","service_zone": positional load.
-- (\copy does not interpolate variables: assemble, then execute)
\set copy_cmd '\\copy raw.taxi_zone (location_id, borough, zone, service_zone) FROM ' :'zones_csv' ' WITH (FORMAT csv, HEADER true)'
:copy_cmd

CALL etl.sp_load_dim_zone(nullif(:'effective_ts', '')::timestamp);

COMMIT;

SELECT count(*)                              AS zone_versions,
       count(*) FILTER (WHERE is_current)    AS current_zones,
       count(*) FILTER (WHERE NOT is_current) AS historic_versions,
       count(*) FILTER (WHERE is_airport AND is_current) AS airport_zones
FROM dw.dim_zone
WHERE zone_sk > 0;
