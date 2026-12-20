-- Deployment produced every expected object, and deploy is re-runnable.
DO $$
DECLARE
    v_missing text;
BEGIN
    ASSERT (SELECT count(*) FROM meta.schema_migration) = 8,
           'expected 8 applied migrations';

    SELECT string_agg(s, ', ') INTO v_missing
    FROM unnest(ARRAY['meta', 'util', 'raw', 'stg', 'dw', 'mart', 'etl']) AS s
    WHERE NOT EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = s);
    ASSERT v_missing IS NULL, format('missing schemas: %s', v_missing);

    SELECT string_agg(t, ', ') INTO v_missing
    FROM unnest(ARRAY[
        'raw.green_trip', 'raw.taxi_zone', 'stg.green_trip', 'stg.green_trip_reject',
        'dw.dim_date', 'dw.dim_time', 'dw.dim_zone', 'dw.dim_vendor', 'dw.dim_payment_type',
        'dw.dim_rate_code', 'dw.dim_trip_profile', 'dw.fact_trip', 'dw.fact_trip_default',
        'mart.mv_daily_borough_kpi', 'mart.mv_zone_hourly_profile',
        'mart.v_monthly_od_flow', 'mart.v_payment_mix', 'meta.v_run_summary'
    ]) AS t
    WHERE to_regclass(t) IS NULL;
    ASSERT v_missing IS NULL, format('missing relations: %s', v_missing);

    ASSERT (SELECT relkind FROM pg_class WHERE oid = 'dw.fact_trip'::regclass) = 'p',
           'dw.fact_trip must be partitioned';

    ASSERT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'btree_gist'),
           'btree_gist extension missing';

    ASSERT (SELECT count(*) FROM pg_roles WHERE rolname IN ('tlc_etl', 'tlc_analyst')) = 2,
           'pipeline roles missing';

    -- the pipeline API surface exists with the expected signatures
    ASSERT to_regprocedure('etl.sp_run_batch(bigint)')               IS NOT NULL, 'etl.sp_run_batch missing';
    ASSERT to_regprocedure('etl.sp_load_fact(bigint)')               IS NOT NULL, 'etl.sp_load_fact missing';
    ASSERT to_regprocedure('etl.sp_run_dq(bigint)')                  IS NOT NULL, 'etl.sp_run_dq missing';
    ASSERT to_regprocedure('util.fn_ensure_monthly_partition(regclass,date)') IS NOT NULL,
           'util.fn_ensure_monthly_partition missing';

    -- analysts can read gold but not bronze
    ASSERT has_table_privilege('tlc_analyst', 'dw.fact_trip', 'SELECT'),
           'tlc_analyst must read dw.fact_trip';
    ASSERT NOT has_table_privilege('tlc_analyst', 'raw.green_trip', 'SELECT'),
           'tlc_analyst must not read raw';
    ASSERT NOT has_function_privilege('tlc_analyst', 'etl.sp_run_batch(bigint)', 'EXECUTE'),
           'tlc_analyst must not execute pipeline procedures';
END
$$;
